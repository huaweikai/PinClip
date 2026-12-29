use std::collections::VecDeque;

use serde::{Deserialize, Serialize};

use super::store::{ClipItem, ClipKind};

const MAX_STACK_ITEMS: usize = 100;
const PREVIEW_MAX_CHARS: usize = 80;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PasteStackOrder {
    /// Queue: first copied, first pasted (default).
    Fifo,
    /// Stack: last copied, first pasted.
    Lifo,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PasteStackEntry {
    pub item_id: i64,
    pub kind: ClipKind,
    pub preview: String,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
}

impl PasteStackEntry {
    pub fn from_text(item_id: i64, text: &str) -> Self {
        Self {
            item_id,
            kind: ClipKind::Text,
            preview: collapse_preview(text),
            image_width: None,
            image_height: None,
        }
    }

    pub fn from_image(item_id: i64, width: u32, height: u32) -> Self {
        Self {
            item_id,
            kind: ClipKind::Image,
            preview: format!("{width}×{height}"),
            image_width: Some(width),
            image_height: Some(height),
        }
    }

    pub fn from_files(item_id: i64, paths: &[String]) -> Self {
        let first = paths
            .first()
            .and_then(|p| p.rsplit(['/', '\\']).next())
            .unwrap_or("file");
        let preview = if paths.len() > 1 {
            format!("{first} +{}", paths.len() - 1)
        } else {
            first.to_string()
        };
        Self {
            item_id,
            kind: ClipKind::File,
            preview,
            image_width: None,
            image_height: None,
        }
    }

    pub fn from_clip_item(item: &ClipItem) -> Self {
        match item.kind {
            ClipKind::Text => {
                let src = item
                    .preview_text
                    .as_deref()
                    .unwrap_or(item.content.as_str());
                Self::from_text(item.id, src)
            }
            ClipKind::Image => Self::from_image(
                item.id,
                item.image_width.unwrap_or(0),
                item.image_height.unwrap_or(0),
            ),
            ClipKind::File => {
                let paths: Vec<String> = item
                    .file_paths
                    .clone()
                    .unwrap_or_else(|| super::store::parse_file_paths(&item.content));
                Self::from_files(item.id, &paths)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PasteStackSnapshot {
    pub active: bool,
    pub recording: bool,
    pub order: PasteStackOrder,
    pub count: usize,
    pub next_item: Option<PasteStackEntry>,
    /// Items ordered in upcoming paste order (`items[0] == next_item`).
    pub items: Vec<PasteStackEntry>,
}

#[derive(Debug, Clone)]
pub struct PasteStackState {
    active: bool,
    recording: bool,
    order: PasteStackOrder,
    /// Stored in insertion (chronological) order.
    /// `Fifo` pops from front; `Lifo` pops from back.
    entries: VecDeque<PasteStackEntry>,
}

impl Default for PasteStackState {
    fn default() -> Self {
        Self {
            active: false,
            recording: false,
            order: PasteStackOrder::Fifo,
            entries: VecDeque::new(),
        }
    }
}

impl PasteStackState {
    pub fn is_recording(&self) -> bool {
        self.active && self.recording
    }

    pub fn start(&mut self) -> PasteStackSnapshot {
        self.active = true;
        self.recording = true;
        self.snapshot()
    }

    pub fn stop(&mut self) -> PasteStackSnapshot {
        self.active = false;
        self.recording = false;
        self.entries.clear();
        self.snapshot()
    }

    pub fn set_recording(&mut self, recording: bool) -> PasteStackSnapshot {
        if self.active {
            self.recording = recording;
        }
        self.snapshot()
    }

    pub fn set_order(&mut self, order: PasteStackOrder) -> PasteStackSnapshot {
        self.order = order;
        self.snapshot()
    }

    /// Appends a newly captured clipboard item when recording is active.
    /// Returns `true` if the stack changed.
    pub fn push_recorded(&mut self, entry: PasteStackEntry) -> bool {
        if !self.is_recording() {
            return false;
        }
        if self.entries.len() >= MAX_STACK_ITEMS {
            self.entries.pop_front();
        }
        self.entries.push_back(entry);
        true
    }

    /// Manually enqueues an item from clipboard history.
    /// Activates the stack if inactive (leaving `recording` false so user-curated items stay clean).
    pub fn enqueue_manual(&mut self, entry: PasteStackEntry) -> PasteStackSnapshot {
        if !self.active {
            self.active = true;
            self.recording = false;
        }
        if self.entries.len() >= MAX_STACK_ITEMS {
            self.entries.pop_front();
        }
        self.entries.push_back(entry);
        self.snapshot()
    }

    pub fn pop_next(&mut self) -> Option<PasteStackEntry> {
        match self.order {
            PasteStackOrder::Fifo => self.entries.pop_front(),
            PasteStackOrder::Lifo => self.entries.pop_back(),
        }
    }

    /// Restores a previously popped entry back to the exact slot it came from (rollback on write error).
    pub fn restore_popped(&mut self, entry: PasteStackEntry) {
        if !self.active {
            return;
        }
        match self.order {
            PasteStackOrder::Fifo => self.entries.push_front(entry),
            PasteStackOrder::Lifo => self.entries.push_back(entry),
        }
    }

    pub fn clear_entries(&mut self) -> PasteStackSnapshot {
        self.entries.clear();
        self.snapshot()
    }

    pub fn remove_item_id(&mut self, item_id: i64) -> bool {
        let before = self.entries.len();
        self.entries.retain(|e| e.item_id != item_id);
        self.entries.len() != before
    }

    pub fn retain_ids<F>(&mut self, mut predicate: F) -> bool
    where
        F: FnMut(i64) -> bool,
    {
        let before = self.entries.len();
        self.entries.retain(|e| predicate(e.item_id));
        self.entries.len() != before
    }

    pub fn snapshot(&self) -> PasteStackSnapshot {
        let ordered: Vec<PasteStackEntry> = match self.order {
            PasteStackOrder::Fifo => self.entries.iter().cloned().collect(),
            PasteStackOrder::Lifo => self.entries.iter().rev().cloned().collect(),
        };
        let next_item = ordered.first().cloned();
        let count = ordered.len();
        PasteStackSnapshot {
            active: self.active,
            recording: self.recording,
            order: self.order,
            count,
            next_item,
            items: ordered,
        }
    }
}

fn collapse_preview(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_space = false;
    let mut count = 0usize;
    for ch in raw.trim().chars() {
        if ch.is_whitespace() {
            if !prev_space && !out.is_empty() {
                if count >= PREVIEW_MAX_CHARS {
                    out.push('…');
                    break;
                }
                out.push(' ');
                count += 1;
                prev_space = true;
            }
        } else {
            if count >= PREVIEW_MAX_CHARS {
                out.push('…');
                break;
            }
            out.push(ch);
            count += 1;
            prev_space = false;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fifo_and_lifo_ordering_work_and_switch_live() {
        let mut st = PasteStackState::default();
        st.start();
        assert!(st.push_recorded(PasteStackEntry::from_text(1, "alpha")));
        assert!(st.push_recorded(PasteStackEntry::from_text(2, "beta")));
        assert!(st.push_recorded(PasteStackEntry::from_text(3, "gamma")));

        let snap = st.snapshot();
        assert_eq!(snap.count, 3);
        assert_eq!(snap.next_item.as_ref().unwrap().item_id, 1);
        assert_eq!(
            snap.items.iter().map(|i| i.item_id).collect::<Vec<_>>(),
            vec![1, 2, 3]
        );

        // Switch to LIFO
        let lifo = st.set_order(PasteStackOrder::Lifo);
        assert_eq!(lifo.next_item.as_ref().unwrap().item_id, 3);
        assert_eq!(
            lifo.items.iter().map(|i| i.item_id).collect::<Vec<_>>(),
            vec![3, 2, 1]
        );

        assert_eq!(st.pop_next().unwrap().item_id, 3);
        // Switch back to FIFO -> pops oldest remaining (1)
        st.set_order(PasteStackOrder::Fifo);
        assert_eq!(st.pop_next().unwrap().item_id, 1);
        assert_eq!(st.pop_next().unwrap().item_id, 2);
        assert!(st.pop_next().is_none());
    }

    #[test]
    fn manual_enqueue_activates_without_auto_recording_and_pauses_cleanly() {
        let mut st = PasteStackState::default();
        let snap = st.enqueue_manual(PasteStackEntry::from_text(10, "  hello\n\tworld  "));
        assert!(snap.active);
        assert!(!snap.recording);
        assert_eq!(snap.next_item.as_ref().unwrap().preview, "hello world");

        // Auto-recorded copies are ignored while recording == false
        assert!(!st.push_recorded(PasteStackEntry::from_text(11, "ignored")));
        assert_eq!(st.snapshot().count, 1);

        // Deleting an item prunes it from the stack
        assert!(st.remove_item_id(10));
        assert_eq!(st.snapshot().count, 0);

        // Stopping resets active & clears entries
        st.start();
        st.push_recorded(PasteStackEntry::from_image(20, 800, 600));
        let stopped = st.stop();
        assert!(!stopped.active);
        assert!(!stopped.recording);
        assert_eq!(stopped.count, 0);
    }
}
