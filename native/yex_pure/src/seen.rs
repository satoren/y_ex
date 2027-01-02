//! The keys of one object as they are read: the first occurrence of a key wins, as in the
//! Elixir decoders.

use std::collections::HashSet;

/// Up to this many keys, comparing with each is faster than hashing.
const FEW: usize = 16;

#[derive(Default)]
pub struct Seen<K> {
    few: Vec<K>,
    many: HashSet<K>,
}

impl<K: std::hash::Hash + Eq + Clone> Seen<K> {
    /// Whether `k` is new.
    pub fn insert(&mut self, k: &K) -> bool {
        if self.few.len() < FEW {
            let new = !self.few.contains(k);
            if new {
                self.few.push(k.clone());
            }
            return new;
        }
        if self.many.is_empty() {
            self.many.extend(self.few.iter().cloned());
        }
        self.many.insert(k.clone())
    }
}
