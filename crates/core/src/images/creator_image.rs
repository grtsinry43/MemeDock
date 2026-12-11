//! Bounded image and animation inspection, preview, and WebP encoding for Creator.
use super::{animated_webp::Sink, export::BoundedWriter, inspect, video_webp::EncodedVideo};
use crate::{
    CoreError, ErrorCode, ResourceLimits, Result,
    creator::{CreatorSourceKind, StaticImageEdit, VideoCrop, VideoEdit, VideoInfo},
    tasks::TaskControl,
};
use image::{
    AnimationDecoder, DynamicImage, ImageDecoder, ImageFormat, ImageReader,
    codecs::{
        gif::GifDecoder,
        png::PngDecoder,
        webp::{WebPDecoder, WebPEncoder},
    },
    imageops::FilterType,
    metadata::Orientation,
};
use memedock_storage::files::{FsBlobStore, StagedFile};
use std::{
    fs::File,
    io::{BufReader, Seek, SeekFrom, Write},
    sync::Arc,
    time::{Duration, Instant},
};

const DEADLINE: Duration = Duration::from_secs(120);
const MAX_SOURCE_FRAMES: usize = 3600;
const MAX_SOURCE_DURATION_MS: u64 = 120_000;
const DEFAULT_ZERO_DELAY_MS: f64 = 100.0;

fn check(control: &TaskControl, started: Instant) -> Result<()> {
    control.check()?;
    if started.elapsed() > DEADLINE {
        return Err(CoreError::new(
            ErrorCode::Timeout,
            "image processing timed out",
        ));
    }
    Ok(())
}

fn delay_ms(delay: image::Delay) -> f64 {
    let (n, d) = delay.numer_denom_ms();
    if n == 0 || d == 0 {
        DEFAULT_ZERO_DELAY_MS
    } else {
        (f64::from(n) / f64::from(d)).max(1.0)
    }
}

fn oriented_dimensions(dimensions: (u32, u32), orientation: Orientation) -> (u32, u32) {
    match orientation {
        Orientation::Rotate90
        | Orientation::Rotate270
        | Orientation::Rotate90FlipH
        | Orientation::Rotate270FlipH => (dimensions.1, dimensions.0),
        _ => dimensions,
    }
}

fn mime_for(format: ImageFormat) -> &'static str {
    match format {
        ImageFormat::Png => "image/png",
        ImageFormat::Jpeg => "image/jpeg",
        ImageFormat::Gif => "image/gif",
        ImageFormat::WebP => "image/webp",
        _ => "application/octet-stream",
    }
}

pub(crate) fn detect_format(source: &StagedFile) -> Result<Option<ImageFormat>> {
    let file = source.open_read()?;
    let format = ImageReader::new(BufReader::new(file))
        .with_guessed_format()
        .map_err(CoreError::from)?
        .format();
    Ok(match format {
        Some(f @ (ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::Gif | ImageFormat::WebP)) => {
            Some(f)
        }
        _ => None,
    })
}

struct OpenedAnimation {
    frames: image::Frames<'static>,
    orientation: Orientation,
    dimensions: (u32, u32),
    mime: &'static str,
}

fn open_animation(
    mut file: File,
    format: ImageFormat,
    limits: &ResourceLimits,
) -> Result<Option<OpenedAnimation>> {
    file.seek(SeekFrom::Start(0))?;
    match format {
        ImageFormat::Gif => {
            let mut decoder = GifDecoder::new(BufReader::new(file)).map_err(inspect::error)?;
            let dimensions = inspect::bounds(&mut decoder, limits)?;
            let orientation = decoder.orientation().map_err(inspect::error)?;
            Ok(Some(OpenedAnimation {
                frames: decoder.into_frames(),
                orientation,
                dimensions,
                mime: mime_for(format),
            }))
        }
        ImageFormat::WebP => {
            let mut decoder = WebPDecoder::new(BufReader::new(file)).map_err(inspect::error)?;
            let dimensions = inspect::bounds(&mut decoder, limits)?;
            let orientation = decoder.orientation().map_err(inspect::error)?;
            if !decoder.has_animation() {
                return Ok(None);
            }
            Ok(Some(OpenedAnimation {
                frames: decoder.into_frames(),
                orientation,
                dimensions,
                mime: mime_for(format),
            }))
        }
        ImageFormat::Png => {
            let mut codec_limits = image::Limits::default();
            codec_limits.max_alloc = Some(limits.max_decode_bytes);
            let mut decoder = PngDecoder::with_limits(BufReader::new(file), codec_limits)
                .map_err(inspect::error)?;
            let dimensions = inspect::bounds(&mut decoder, limits)?;
            let orientation = decoder.orientation().map_err(inspect::error)?;
            if !decoder.is_apng().map_err(inspect::error)? {
                return Ok(None);
            }
            let apng = decoder.apng().map_err(inspect::error)?;
            Ok(Some(OpenedAnimation {
                frames: apng.into_frames(),
                orientation,
                dimensions,
                mime: mime_for(format),
            }))
        }
        _ => Ok(None),
    }
}

pub(crate) fn inspect(
    source: &StagedFile,
    limits: &ResourceLimits,
    control: &TaskControl,
) -> Result<VideoInfo> {
    let started = Instant::now();
    if source.byte_size() > limits.max_file_bytes {
        return Err(CoreError::new(
            ErrorCode::ResourceLimit,
            "image exceeds size limit",
        ));
    }
    let format = detect_format(source)?
        .ok_or_else(|| CoreError::new(ErrorCode::UnsupportedFormat, "unsupported image format"))?;
    let file = source.open_read()?;
    if let Some(anim) = open_animation(file, format, limits)? {
        let mut count = 0usize;
        let mut total_ms = 0.0f64;
        for frame in anim.frames {
            check(control, started)?;
            let frame = frame.map_err(inspect::error)?;
            count += 1;
            if count > MAX_SOURCE_FRAMES {
                return Err(CoreError::new(
                    ErrorCode::ResourceLimit,
                    "animation frame count exceeds limit",
                ));
            }
            total_ms += delay_ms(frame.delay());
            if total_ms > MAX_SOURCE_DURATION_MS as f64 + 1.0 {
                return Err(CoreError::new(
                    ErrorCode::ResourceLimit,
                    "animation duration exceeds limit",
                ));
            }
        }
        if count == 0 {
            return Err(CoreError::new(
                ErrorCode::InvalidImage,
                "image has no display frame",
            ));
        }
        let (width, height) = oriented_dimensions(anim.dimensions, anim.orientation);
        if count == 1 {
            return Ok(VideoInfo {
                kind: CreatorSourceKind::StaticImage,
                mime: anim.mime.into(),
                width,
                height,
                duration_ms: 0,
                frame_rate: 0.0,
            });
        }
        let duration_ms = (total_ms.round() as u64).max(1);
        let frame_rate = ((count as f64 * 1000.0) / (duration_ms as f64)).clamp(1.0, 60.0);
        return Ok(VideoInfo {
            kind: CreatorSourceKind::AnimatedImage,
            mime: anim.mime.into(),
            width,
            height,
            duration_ms,
            frame_rate,
        });
    }
    let decoded = inspect::decode(source.open_read()?, limits, control, false)?;
    Ok(VideoInfo {
        kind: CreatorSourceKind::StaticImage,
        mime: mime_for(format).into(),
        width: decoded.dimensions.0,
        height: decoded.dimensions.1,
        duration_ms: 0,
        frame_rate: 0.0,
    })
}

fn scale_dimensions(width: u32, height: u32, max_edge: u32) -> (u32, u32) {
    let longest = width.max(height);
    if longest <= max_edge {
        return (width.max(1), height.max(1));
    }
    let scale = f64::from(max_edge) / f64::from(longest);
    let ow = ((f64::from(width) * scale).round() as u32).max(1);
    let oh = ((f64::from(height) * scale).round() as u32).max(1);
    (ow, oh)
}

fn crop_and_scale(
    mut image: DynamicImage,
    orientation: Orientation,
    crop: VideoCrop,
    max_edge: u32,
) -> (DynamicImage, u32, u32) {
    image.apply_orientation(orientation);
    let (w, h) = (image.width(), image.height());
    let cx = ((f64::from(w) * crop.x()).floor() as u32).min(w.saturating_sub(1));
    let cy = ((f64::from(h) * crop.y()).floor() as u32).min(h.saturating_sub(1));
    let cw = ((f64::from(w) * crop.width()).round() as u32)
        .max(1)
        .min(w.saturating_sub(cx).max(1));
    let ch = ((f64::from(h) * crop.height()).round() as u32)
        .max(1)
        .min(h.saturating_sub(cy).max(1));
    let cropped = if cx == 0 && cy == 0 && cw == w && ch == h {
        image
    } else {
        image.crop_imm(cx, cy, cw, ch)
    };
    let (ow, oh) = scale_dimensions(cw, ch, max_edge);
    let resized = if (ow, oh) == (cw, ch) {
        cropped
    } else {
        cropped.resize_exact(ow, oh, FilterType::Lanczos3)
    };
    (resized, ow, oh)
}

pub(crate) fn preview_frame(
    source: &StagedFile,
    time_ms: u64,
    limits: &ResourceLimits,
    control: &TaskControl,
) -> Result<DynamicImage> {
    let started = Instant::now();
    let format = detect_format(source)?
        .ok_or_else(|| CoreError::new(ErrorCode::UnsupportedFormat, "unsupported image format"))?;
    if let Some(anim) = open_animation(source.open_read()?, format, limits)? {
        let mut cursor = 0.0f64;
        let mut chosen = None;
        for frame in anim.frames {
            check(control, started)?;
            let frame = frame.map_err(inspect::error)?;
            let end = cursor + delay_ms(frame.delay());
            chosen = Some(frame);
            if end > time_ms as f64 {
                break;
            }
            cursor = end;
        }
        let frame = chosen
            .ok_or_else(|| CoreError::new(ErrorCode::InvalidImage, "image has no display frame"))?;
        let image = DynamicImage::ImageRgba8(frame.into_buffer());
        let (resized, _, _) = crop_and_scale(image, anim.orientation, VideoCrop::default(), 192);
        return Ok(resized);
    }
    let decoded = inspect::decode(source.open_read()?, limits, control, false)?;
    let (resized, _, _) = crop_and_scale(
        decoded.image,
        Orientation::NoTransforms,
        VideoCrop::default(),
        192,
    );
    Ok(resized)
}

fn encoding(error: Box<dyn std::error::Error + Send + Sync>) -> CoreError {
    match error.downcast::<CoreError>() {
        Ok(error) => *error,
        Err(error) => CoreError::caused(
            ErrorCode::InvalidImage,
            "WebP encoding failed",
            std::io::Error::other(error.to_string()),
        ),
    }
}

pub(crate) fn encode_animated(
    source: &StagedFile,
    edit: VideoEdit,
    blobs: &FsBlobStore,
    limits: &ResourceLimits,
    available: u64,
    control: &Arc<TaskControl>,
) -> Result<EncodedVideo> {
    let started = Instant::now();
    let format = detect_format(source)?
        .ok_or_else(|| CoreError::new(ErrorCode::UnsupportedFormat, "unsupported image format"))?;
    let anim = open_animation(source.open_read()?, format, limits)?
        .ok_or_else(|| CoreError::new(ErrorCode::InvalidInput, "source image is not animated"))?;
    let pending = blobs.create_staging()?;
    let result = (|| {
        let mut sink: Option<Sink<'_>> = None;
        let mut dimensions = (0u32, 0u32);
        let duration = edit.output_duration_ms();
        let mut sample = 0u64;
        let mut sample_index = 0u64;
        let mut cursor_ms = 0.0f64;
        let mut previous: Option<(Vec<u8>, u32, u32)> = None;
        control.stage("encoding_webp");

        let mut emit = |pixels: &[u8], w: u32, h: u32, start: u64, end: u64| -> Result<()> {
            check(control, started)?;
            if sink.is_none() {
                sink = Some(
                    Sink::for_video(
                        w,
                        h,
                        control,
                        pending.path(),
                        available.min(limits.max_file_bytes),
                        edit.quality(),
                    )
                    .map_err(encoding)?,
                );
                dimensions = (w, h);
            }
            sink.as_mut()
                .ok_or_else(|| CoreError::internal("WebP sink missing"))?
                .add(pixels, start as i32, end as i32)
                .map_err(encoding)?;
            Ok(())
        };

        for frame in anim.frames {
            check(control, started)?;
            let frame = frame.map_err(inspect::error)?;
            let t0 = cursor_ms;
            let t1 = t0 + delay_ms(frame.delay());
            cursor_ms = t1;

            while sample < duration
                && (edit.start_ms() as f64 + (sample as f64) * edit.speed()) < t0
            {
                if let Some((pixels, w, h)) = &previous {
                    sample_index += 1;
                    let end = (sample_index * 1000 / u64::from(edit.fps())).min(duration);
                    emit(pixels, *w, *h, sample, end)?;
                    sample = end;
                } else {
                    break;
                }
            }
            if t0 >= edit.end_ms() as f64 {
                break;
            }
            let next_sample_source_ms = edit.start_ms() as f64 + (sample as f64) * edit.speed();
            if t1 > next_sample_source_ms || previous.is_none() {
                let image = DynamicImage::ImageRgba8(frame.into_buffer());
                let (resized, ow, oh) =
                    crop_and_scale(image, anim.orientation, edit.crop(), edit.max_edge());
                previous = Some((resized.to_rgba8().into_raw(), ow, oh));
            }
        }

        let (pixels, w, h) = previous.ok_or_else(|| {
            CoreError::new(ErrorCode::InvalidImage, "animation selection has no frames")
        })?;
        while sample < duration {
            check(control, started)?;
            sample_index += 1;
            let end = (sample_index * 1000 / u64::from(edit.fps())).min(duration);
            emit(&pixels, w, h, sample, end)?;
            sample = end;
        }
        sink.ok_or_else(|| CoreError::new(ErrorCode::InvalidImage, "no frames encoded"))?
            .finish()
            .map_err(encoding)?;
        check(control, started)?;
        control.stage("validating_creation");
        let checked = inspect::decode(File::open(pending.path())?, limits, control, true)?;
        if checked.format != memedock_domain::asset::ImageFormat::WebP {
            return Err(CoreError::new(
                ErrorCode::CorruptData,
                "creation format mismatch",
            ));
        }
        check(control, started)?;
        let staged = pending.finish(available.min(limits.max_file_bytes), || {
            control.is_cancelled()
        })?;
        Ok(EncodedVideo {
            staged,
            width: dimensions.0,
            height: dimensions.1,
        })
    })();
    if result.is_err() {
        pending.discard()?;
    }
    result
}

fn extract_static_vp8_webp(encoded: &[u8]) -> Result<Vec<u8>> {
    if encoded.len() < 12 || &encoded[..4] != b"RIFF" || &encoded[8..12] != b"WEBP" {
        return Err(CoreError::new(
            ErrorCode::InvalidImage,
            "invalid encoded WebP frame",
        ));
    }
    let mut at = 12usize;
    while at.checked_add(8).is_some_and(|end| end <= encoded.len()) {
        let size = u32::from_le_bytes(
            encoded[at + 4..at + 8]
                .try_into()
                .map_err(|_| CoreError::internal("chunk size slice"))?,
        ) as usize;
        let next = at
            .checked_add(8)
            .and_then(|v| v.checked_add(size))
            .and_then(|v| v.checked_add(size % 2))
            .ok_or_else(|| CoreError::new(ErrorCode::InvalidImage, "WebP chunk overflow"))?;
        if next > encoded.len() {
            return Err(CoreError::new(
                ErrorCode::InvalidImage,
                "truncated WebP chunk",
            ));
        }
        let tag = &encoded[at..at + 4];
        if tag == b"VP8 " || tag == b"VP8L" {
            let chunk = &encoded[at..next];
            let riff_size = u32::try_from(4 + chunk.len())
                .map_err(|_| CoreError::new(ErrorCode::ResourceLimit, "WebP exceeds limit"))?;
            let mut out = Vec::with_capacity(12 + chunk.len());
            out.extend_from_slice(b"RIFF");
            out.extend_from_slice(&riff_size.to_le_bytes());
            out.extend_from_slice(b"WEBP");
            out.extend_from_slice(chunk);
            return Ok(out);
        }
        at = next;
    }
    Err(CoreError::new(
        ErrorCode::InvalidImage,
        "encoded WebP image chunk missing",
    ))
}

pub(crate) fn encode_static(
    source: &StagedFile,
    edit: StaticImageEdit,
    blobs: &FsBlobStore,
    limits: &ResourceLimits,
    available: u64,
    control: &Arc<TaskControl>,
) -> Result<EncodedVideo> {
    let started = Instant::now();
    check(control, started)?;
    let decoded = inspect::decode(source.open_read()?, limits, control, false)?;
    let (resized, width, height) = crop_and_scale(
        decoded.image,
        Orientation::NoTransforms,
        edit.crop(),
        edit.max_edge(),
    );
    let rgba = resized.to_rgba8();
    let has_alpha = rgba.as_raw().chunks_exact(4).any(|p| p[3] != 255);
    control.stage("encoding_webp");
    let max_bytes = available.min(limits.max_file_bytes);
    let pending = blobs.create_staging()?;
    let result = (|| -> Result<EncodedVideo> {
        let file = File::options()
            .write(true)
            .truncate(true)
            .open(pending.path())?;
        let mut writer = BoundedWriter {
            file,
            remaining: max_bytes,
            control,
            exceeded: false,
        };
        if !has_alpha {
            let options = webp_animation::EncoderOptions {
                kmax: 1,
                encoding_config: Some(webp_animation::EncodingConfig::new_lossy(f32::from(
                    edit.quality(),
                ))),
                ..Default::default()
            };
            let mut encoder = webp_animation::Encoder::new_with_options((width, height), options)
                .map_err(|e| encoding(Box::new(e)))?;
            encoder
                .add_frame(rgba.as_raw(), 0)
                .map_err(|e| encoding(Box::new(e)))?;
            let raw = encoder.finalize(1).map_err(|e| encoding(Box::new(e)))?;
            let static_webp = extract_static_vp8_webp(&raw)?;
            writer.write_all(&static_webp)?;
        } else {
            WebPEncoder::new_lossless(&mut writer)
                .encode(
                    rgba.as_raw(),
                    width,
                    height,
                    image::ExtendedColorType::Rgba8,
                )
                .map_err(|e| {
                    CoreError::caused(ErrorCode::InvalidImage, "WebP encoding failed", e)
                })?;
        }
        writer.flush()?;
        drop(writer);
        check(control, started)?;
        control.stage("validating_creation");
        let checked = inspect::decode(File::open(pending.path())?, limits, control, false)?;
        if checked.format != memedock_domain::asset::ImageFormat::WebP || checked.animated {
            return Err(CoreError::new(
                ErrorCode::CorruptData,
                "creation format mismatch",
            ));
        }
        let staged = pending.finish(max_bytes, || control.is_cancelled())?;
        Ok(EncodedVideo {
            staged,
            width,
            height,
        })
    })();
    if result.is_err() {
        pending.discard()?;
    }
    result
}
