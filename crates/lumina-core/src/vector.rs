use std::collections::HashMap;

/// Lightweight in-memory cosine similarity store for natural-language image search
/// (backed by SigLIP 2 / Chinese-CLIP embeddings in M3, swappable with `usearch` HNSW).
#[derive(Default)]
pub struct VectorIndex {
    embeddings: HashMap<String, Vec<f32>>,
    dim: Option<usize>,
}

impl VectorIndex {
    /// Inserts (or replaces) an embedding. Returns `false` and ignores the vector when it is
    /// empty or its dimension differs from the vectors already stored.
    pub fn insert(&mut self, asset_id: String, embedding: Vec<f32>) -> bool {
        if embedding.is_empty()
            || embedding.iter().any(|x| !x.is_finite())
            || self.dim.is_some_and(|d| d != embedding.len())
        {
            return false;
        }
        let Some(normalized) = normalize(&embedding) else {
            return false;
        };
        self.dim = Some(embedding.len());
        self.embeddings.insert(asset_id, normalized);
        true
    }

    pub fn remove(&mut self, asset_id: &str) {
        self.embeddings.remove(asset_id);
        if self.embeddings.is_empty() {
            self.dim = None;
        }
    }

    pub fn len(&self) -> usize {
        self.embeddings.len()
    }

    pub fn is_empty(&self) -> bool {
        self.embeddings.is_empty()
    }

    /// Returns top-k `(asset_id, similarity_score)` pairs sorted descending.
    pub fn search(&self, query_embedding: &[f32], top_k: usize) -> Vec<(String, f32)> {
        if top_k == 0 || self.dim != Some(query_embedding.len()) {
            return Vec::new();
        }
        let Some(q) = normalize(query_embedding) else {
            return Vec::new();
        };
        let mut scored: Vec<(&String, f32)> = self
            .embeddings
            .iter()
            .map(|(id, vec)| (id, dot(&q, vec)))
            .collect();
        if scored.len() > top_k {
            scored.select_nth_unstable_by(top_k - 1, |a, b| b.1.total_cmp(&a.1));
            scored.truncate(top_k);
        }
        scored.sort_by(|a, b| b.1.total_cmp(&a.1));
        scored
            .into_iter()
            .map(|(id, score)| (id.clone(), score))
            .collect()
    }
}

fn normalize(v: &[f32]) -> Option<Vec<f32>> {
    let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    if norm == 0.0 || !norm.is_finite() {
        return None;
    }
    Some(v.iter().map(|x| x / norm).collect())
}

fn dot(a: &[f32], b: &[f32]) -> f32 {
    a.iter().zip(b.iter()).map(|(x, y)| x * y).sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranks_by_cosine_and_rejects_bad_dims() {
        let mut idx = VectorIndex::default();
        assert!(idx.insert("a".into(), vec![1.0, 0.0]));
        assert!(idx.insert("b".into(), vec![0.0, 1.0]));
        assert!(idx.insert("c".into(), vec![0.7, 0.7]));
        assert!(!idx.insert("bad".into(), vec![1.0, 0.0, 0.0]));
        assert!(!idx.insert("nan".into(), vec![f32::NAN, 1.0]));
        assert!(!idx.insert("zero".into(), vec![0.0, 0.0]));

        assert!(idx.search(&[0.0, 0.0], 2).is_empty());
        assert!(idx.search(&[f32::NAN, 0.0], 2).is_empty());
        let hits = idx.search(&[1.0, 0.1], 2);
        assert_eq!(
            hits.iter().map(|h| h.0.as_str()).collect::<Vec<_>>(),
            ["a", "c"]
        );
        assert!(idx.search(&[1.0, 0.0, 0.0], 2).is_empty());
    }
}
