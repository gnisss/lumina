use std::collections::HashMap;
use std::path::Path;

use anyhow::Result;
use image::{DynamicImage, GenericImageView};
use lumina_core::models::ColorSwatch;

const SAMPLE_SIZE: u32 = 128;
const MAX_ITERATIONS: usize = 20;
const MIN_SEED_DISTANCE: f32 = 0.04;

/// Extracts dominant colors and their pixel coverage ratio (0.0..=1.0).
pub fn extract_dominant_colors(image_path: &Path, top_n: usize) -> Result<Vec<ColorSwatch>> {
    Ok(dominant_colors(&image::open(image_path)?, top_n))
}

/// Extracts visual dominant colors using OKLab clustering.
///
/// RGB channel distance makes red, green and blue areas behave unevenly and
/// averaging in RGB often produces muddy brown or gray swatches. Pixels are
/// clustered and averaged in OKLab, then converted back to sRGB for display.
/// Transparent pixels are ignored and translucent pixels are composited onto
/// the same white background used by the JPEG thumbnail preview.
pub fn dominant_colors(img: &DynamicImage, top_n: usize) -> Vec<ColorSwatch> {
    if top_n == 0 {
        return Vec::new();
    }

    let resized;
    let small = if img.width() > SAMPLE_SIZE || img.height() > SAMPLE_SIZE {
        resized = img.thumbnail(SAMPLE_SIZE, SAMPLE_SIZE);
        &resized
    } else {
        img
    };

    let mut pixels = Vec::with_capacity((small.width() * small.height()) as usize);
    for (_, _, px) in small.pixels() {
        let [r, g, b, a] = px.0;
        if a == 0 {
            continue;
        }
        let alpha = u16::from(a);
        let composite = |c: u8| ((u16::from(c) * alpha + 255 * (255 - alpha)) / 255) as u8;
        let rgb = [composite(r), composite(g), composite(b)];
        pixels.push(Pixel {
            rgb,
            lab: rgb_to_oklab(rgb),
        });
    }
    if pixels.is_empty() {
        return Vec::new();
    }

    let cluster_count = top_n
        .saturating_mul(2)
        .max(top_n.saturating_add(3))
        .min(12)
        .min(pixels.len());
    let mut centroids = initial_centroids(&pixels, cluster_count);
    if centroids.is_empty() {
        return Vec::new();
    }
    let cluster_count = centroids.len();
    let mut assignments = vec![usize::MAX; pixels.len()];

    for _ in 0..MAX_ITERATIONS {
        let mut sums = vec![[0.0_f64; 3]; cluster_count];
        let mut counts = vec![0usize; cluster_count];
        let mut changed = false;

        for (index, pixel) in pixels.iter().enumerate() {
            let nearest = nearest_centroid(pixel.lab, &centroids);
            if assignments[index] != nearest {
                changed = true;
                assignments[index] = nearest;
            }
            counts[nearest] += 1;
            for channel in 0..3 {
                sums[nearest][channel] += f64::from(pixel.lab[channel]);
            }
        }

        let mut next = centroids.clone();
        for index in 0..cluster_count {
            if counts[index] > 0 {
                next[index] = [
                    (sums[index][0] / counts[index] as f64) as f32,
                    (sums[index][1] / counts[index] as f64) as f32,
                    (sums[index][2] / counts[index] as f64) as f32,
                ];
            }
        }
        let stable = next
            .iter()
            .zip(&centroids)
            .all(|(a, b)| oklab_distance(*a, *b) < 0.000001);
        centroids = next;
        if stable || !changed {
            break;
        }
    }

    let mut counts = vec![0usize; cluster_count];
    for &cluster in &assignments {
        if cluster < cluster_count {
            counts[cluster] += 1;
        }
    }

    let mut clusters: Vec<_> = (0..cluster_count)
        .filter(|&index| counts[index] > 0)
        .map(|index| Cluster {
            centroid: centroids[index],
            count: counts[index],
        })
        .collect();
    reduce_clusters(&mut clusters, top_n);
    clusters.sort_by(|a, b| {
        b.count.cmp(&a.count).then(
            a.centroid
                .partial_cmp(&b.centroid)
                .unwrap_or(std::cmp::Ordering::Equal),
        )
    });

    clusters
        .into_iter()
        .map(|cluster| {
            let [r, g, b] = oklab_to_rgb(cluster.centroid);
            ColorSwatch {
                hex: format!("#{r:02X}{g:02X}{b:02X}"),
                ratio: cluster.count as f32 / pixels.len() as f32,
            }
        })
        .collect()
}

#[derive(Clone, Copy)]
struct Pixel {
    rgb: [u8; 3],
    lab: [f32; 3],
}

struct Cluster {
    centroid: [f32; 3],
    count: usize,
}

impl Cluster {
    fn distance_to(&self, other: &Self) -> f32 {
        oklab_distance(self.centroid, other.centroid)
    }
}

fn merge_cluster_into(clusters: &mut Vec<Cluster>, source_index: usize, destination_index: usize) {
    let source = clusters.swap_remove(source_index);
    let destination_index = if destination_index > source_index {
        destination_index - 1
    } else {
        destination_index
    };
    let destination = &mut clusters[destination_index];
    let total = destination.count + source.count;
    let destination_weight = destination.count as f32 / total as f32;
    let source_weight = source.count as f32 / total as f32;
    destination.centroid = [
        destination.centroid[0] * destination_weight + source.centroid[0] * source_weight,
        destination.centroid[1] * destination_weight + source.centroid[1] * source_weight,
        destination.centroid[2] * destination_weight + source.centroid[2] * source_weight,
    ];
    destination.count = total;
}

fn reduce_clusters(clusters: &mut Vec<Cluster>, target: usize) {
    while clusters.len() > target {
        let Some((smallest, _)) = clusters
            .iter()
            .enumerate()
            .min_by_key(|(_, cluster)| cluster.count)
        else {
            break;
        };
        let nearest = clusters
            .iter()
            .enumerate()
            .filter(|(index, _)| *index != smallest)
            .min_by(|(_, a), (_, b)| {
                clusters[smallest]
                    .distance_to(a)
                    .partial_cmp(&clusters[smallest].distance_to(b))
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .map(|(index, _)| index);
        let Some(nearest) = nearest else { break };

        merge_cluster_into(clusters, smallest, nearest);
    }
}

#[derive(Default)]
struct SeedBucket {
    count: usize,
    red: u64,
    green: u64,
    blue: u64,
}

fn initial_centroids(pixels: &[Pixel], count: usize) -> Vec<[f32; 3]> {
    let mut buckets: HashMap<(u8, u8, u8), SeedBucket> = HashMap::new();
    for pixel in pixels {
        let [r, g, b] = pixel.rgb;
        let bucket = buckets.entry((r / 16, g / 16, b / 16)).or_default();
        bucket.count += 1;
        bucket.red += u64::from(r);
        bucket.green += u64::from(g);
        bucket.blue += u64::from(b);
    }

    let mut candidates: Vec<_> = buckets
        .into_values()
        .map(|bucket| {
            let rgb = [
                (bucket.red / bucket.count as u64) as u8,
                (bucket.green / bucket.count as u64) as u8,
                (bucket.blue / bucket.count as u64) as u8,
            ];
            (rgb_to_oklab(rgb), bucket.count)
        })
        .collect();
    candidates.sort_by_key(|candidate| std::cmp::Reverse(candidate.1));

    let mut result = Vec::with_capacity(count);
    for (candidate, _) in &candidates {
        if result
            .iter()
            .all(|existing| oklab_distance(*existing, *candidate).sqrt() >= MIN_SEED_DISTANCE)
        {
            result.push(*candidate);
        }
        if result.len() == count {
            return result;
        }
    }
    result
}

fn oklab_distance(a: [f32; 3], b: [f32; 3]) -> f32 {
    let dl = a[0] - b[0];
    let da = a[1] - b[1];
    let db = a[2] - b[2];
    dl * dl + da * da + db * db
}

fn nearest_centroid(pixel: [f32; 3], centroids: &[[f32; 3]]) -> usize {
    centroids
        .iter()
        .enumerate()
        .min_by(|(_, a), (_, b)| {
            oklab_distance(pixel, **a)
                .partial_cmp(&oklab_distance(pixel, **b))
                .unwrap_or(std::cmp::Ordering::Equal)
        })
        .map_or(0, |(index, _)| index)
}

#[allow(clippy::excessive_precision)]
fn rgb_to_oklab([r, g, b]: [u8; 3]) -> [f32; 3] {
    let r = srgb_to_linear(f32::from(r) / 255.0);
    let g = srgb_to_linear(f32::from(g) / 255.0);
    let b = srgb_to_linear(f32::from(b) / 255.0);

    let l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
    let m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
    let s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;
    let l = l.cbrt();
    let m = m.cbrt();
    let s = s.cbrt();

    [
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    ]
}

#[allow(clippy::excessive_precision)]
fn oklab_to_rgb([lab_l, a, b]: [f32; 3]) -> [u8; 3] {
    let l_root = lab_l + 0.3963377774 * a + 0.2158037573 * b;
    let m_root = lab_l - 0.1055613458 * a - 0.0638541728 * b;
    let s_root = lab_l - 0.0894841775 * a - 1.2914855480 * b;
    let l = l_root.powi(3);
    let m = m_root.powi(3);
    let s = s_root.powi(3);

    [
        linear_to_srgb(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
        linear_to_srgb(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
        linear_to_srgb(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
    ]
}

fn srgb_to_linear(value: f32) -> f32 {
    if value <= 0.04045 {
        value / 12.92
    } else {
        ((value + 0.055) / 1.055).powf(2.4)
    }
}

fn linear_to_srgb(value: f32) -> u8 {
    let value = value.clamp(0.0, 1.0);
    let encoded = if value <= 0.0031308 {
        value * 12.92
    } else {
        1.055 * value.powf(1.0 / 2.4) - 0.055
    };
    (encoded * 255.0).round() as u8
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{Rgba, RgbaImage};

    #[test]
    fn computes_ratios_and_skips_transparent() {
        let mut img = RgbaImage::from_pixel(10, 10, Rgba([255, 0, 0, 255]));
        for x in 0..5 {
            for y in 0..10 {
                img.put_pixel(x, y, Rgba([0, 0, 0, 0]));
            }
        }
        let swatches = dominant_colors(&DynamicImage::ImageRgba8(img), 3);
        assert_eq!(swatches.len(), 1);
        assert_eq!(swatches[0].hex, "#FF0000");
        assert!((swatches[0].ratio - 1.0).abs() < f32::EPSILON);
    }

    #[test]
    fn composites_semitransparent_pixels_like_the_thumbnail() {
        let img = RgbaImage::from_pixel(2, 1, Rgba([255, 0, 0, 128]));
        let swatches = dominant_colors(&DynamicImage::ImageRgba8(img), 1);
        assert_eq!(swatches[0].hex, "#FF7F7F");
    }

    #[test]
    fn merges_nearby_shades_into_one_visual_color() {
        let mut img = RgbaImage::new(10, 1);
        for x in 0..10 {
            let x = x as u8;
            img.put_pixel(x as u32, 0, Rgba([90 + x, 70 + x, 68 + x, 255]));
        }
        let swatches = dominant_colors(&DynamicImage::ImageRgba8(img), 2);
        assert_eq!(swatches.len(), 1);
        assert!((swatches[0].ratio - 1.0).abs() < f32::EPSILON);
    }

    #[test]
    fn round_trips_primary_srgb_colors() {
        for rgb in [
            [255, 0, 0],
            [0, 255, 0],
            [0, 0, 255],
            [255, 255, 255],
            [0, 0, 0],
        ] {
            let decoded = oklab_to_rgb(rgb_to_oklab(rgb));
            for (actual, expected) in decoded.into_iter().zip(rgb) {
                assert!((i16::from(actual) - i16::from(expected)).abs() <= 1);
            }
        }
    }
}
