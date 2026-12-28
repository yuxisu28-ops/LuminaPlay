//! Scoped native HTML document registry powered by `dom_query`.
//! Documents are tied to a `callId` so cancelling or finishing a call releases
//! all native DOM handles immediately.

use dom_query::{Document, NodeId};
use ovp_model::{OvpError, Result};
use std::collections::{BTreeMap, HashMap};

pub const MAX_HTML_INPUT_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_OPEN_DOCS: usize = 32;
pub const MAX_HANDLES_PER_DOC: usize = 16_384;

struct StoredDoc {
    owner_call_id: String,
    doc: Document,
    handles: Vec<NodeId>,
    by_node: HashMap<NodeId, usize>,
}

impl StoredDoc {
    fn intern(&mut self, id: NodeId) -> Result<usize> {
        if let Some(&idx) = self.by_node.get(&id) {
            return Ok(idx);
        }
        if self.handles.len() >= MAX_HANDLES_PER_DOC {
            return Err(OvpError::invalid("exceeded maximum HTML node handles per document"));
        }
        let idx = self.handles.len();
        self.handles.push(id);
        self.by_node.insert(id, idx);
        Ok(idx)
    }

    fn resolve(&self, handle: usize) -> Result<NodeId> {
        self.handles
            .get(handle)
            .copied()
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))
    }
}

#[derive(Default)]
pub struct HtmlRegistry {
    next_id: u64,
    docs: HashMap<u64, StoredDoc>,
}

impl HtmlRegistry {
    pub fn parse(&mut self, call_id: &str, html: &str) -> Result<(u64, usize, String)> {
        if html.len() > MAX_HTML_INPUT_BYTES {
            return Err(OvpError::invalid(format!(
                "HTML input exceeds {} byte limit",
                MAX_HTML_INPUT_BYTES
            )));
        }
        if self.docs.len() >= MAX_OPEN_DOCS {
            return Err(OvpError::invalid(format!(
                "exceeded maximum open HTML documents ({MAX_OPEN_DOCS})"
            )));
        }
        self.next_id += 1;
        let doc_id = self.next_id;
        let doc = Document::from(html);
        let root = doc.root();
        let root_id = root.id;
        let tag = root
            .node_name()
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_else(|| "#document".to_string());
        let mut stored = StoredDoc {
            owner_call_id: call_id.to_string(),
            doc,
            handles: Vec::new(),
            by_node: HashMap::new(),
        };
        let root_handle = stored.intern(root_id)?;
        self.docs.insert(doc_id, stored);
        Ok((doc_id, root_handle, tag))
    }

    pub fn release_call(&mut self, call_id: &str) {
        self.docs.retain(|_, stored| stored.owner_call_id != call_id);
    }

    pub fn clear(&mut self) {
        self.docs.clear();
    }

    pub fn open_count(&self) -> usize {
        self.docs.len()
    }

    fn get_doc(&self, doc_id: u64) -> Result<&StoredDoc> {
        self.docs
            .get(&doc_id)
            .ok_or_else(|| OvpError::invalid("HTML document handle has been released"))
    }

    fn get_doc_mut(&mut self, doc_id: u64) -> Result<&mut StoredDoc> {
        self.docs
            .get_mut(&doc_id)
            .ok_or_else(|| OvpError::invalid("HTML document handle has been released"))
    }

    pub fn select(
        &mut self,
        doc_id: u64,
        handle: usize,
        selector: &str,
    ) -> Result<Vec<(usize, String)>> {
        let stored = self.get_doc_mut(doc_id)?;
        let node_id = stored.resolve(handle)?;
        let raw_matches: Vec<(NodeId, String)> = {
            let node = stored
                .doc
                .tree
                .get(&node_id)
                .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
            let wrapper = dom_query::Selection::from(node);
            let matcher = dom_query::Matcher::new(selector)
                .map_err(|_| OvpError::invalid(format!("invalid CSS selector: {selector}")))?;
            let matched = wrapper.select_matcher(&matcher);
            matched
                .nodes()
                .iter()
                .map(|n| {
                    let tag = n
                        .node_name()
                        .map(|s| s.to_ascii_lowercase())
                        .unwrap_or_default();
                    (n.id, tag)
                })
                .collect()
        };

        let mut out = Vec::with_capacity(raw_matches.len());
        for (nid, tag) in raw_matches {
            out.push((stored.intern(nid)?, tag));
        }
        Ok(out)
    }

    pub fn text(&self, doc_id: u64, handle: usize) -> Result<String> {
        let stored = self.get_doc(doc_id)?;
        let node = stored
            .doc
            .tree
            .get(&stored.resolve(handle)?)
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
        Ok(node.text().to_string())
    }

    pub fn own_text(&self, doc_id: u64, handle: usize) -> Result<String> {
        let stored = self.get_doc(doc_id)?;
        let node = stored
            .doc
            .tree
            .get(&stored.resolve(handle)?)
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
        Ok(node.immediate_text().to_string())
    }

    pub fn attr(&self, doc_id: u64, handle: usize, name: &str) -> Result<Option<String>> {
        let stored = self.get_doc(doc_id)?;
        let node = stored
            .doc
            .tree
            .get(&stored.resolve(handle)?)
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
        Ok(node.attr(name).map(|v| v.to_string()))
    }

    pub fn attrs(&self, doc_id: u64, handle: usize) -> Result<BTreeMap<String, String>> {
        let stored = self.get_doc(doc_id)?;
        let node = stored
            .doc
            .tree
            .get(&stored.resolve(handle)?)
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
        let mut map = BTreeMap::new();
        for a in node.attrs() {
            map.insert(a.name.local.to_string(), a.value.to_string());
        }
        Ok(map)
    }

    pub fn inner_html(&self, doc_id: u64, handle: usize) -> Result<String> {
        let stored = self.get_doc(doc_id)?;
        let node = stored
            .doc
            .tree
            .get(&stored.resolve(handle)?)
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
        Ok(node.inner_html().to_string())
    }

    pub fn outer_html(&self, doc_id: u64, handle: usize) -> Result<String> {
        let stored = self.get_doc(doc_id)?;
        let node = stored
            .doc
            .tree
            .get(&stored.resolve(handle)?)
            .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
        Ok(node.html().to_string())
    }

    pub fn parent(&mut self, doc_id: u64, handle: usize) -> Result<Option<(usize, String)>> {
        let stored = self.get_doc_mut(doc_id)?;
        let node_id = stored.resolve(handle)?;
        let parent_info = {
            let node = stored
                .doc
                .tree
                .get(&node_id)
                .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
            node.parent().map(|p| {
                let tag = p
                    .node_name()
                    .map(|s| s.to_ascii_lowercase())
                    .unwrap_or_default();
                (p.id, tag)
            })
        };
        match parent_info {
            Some((pid, tag)) => Ok(Some((stored.intern(pid)?, tag))),
            None => Ok(None),
        }
    }

    pub fn children(&mut self, doc_id: u64, handle: usize) -> Result<Vec<(usize, String)>> {
        let stored = self.get_doc_mut(doc_id)?;
        let node_id = stored.resolve(handle)?;
        let raw_children: Vec<(NodeId, String)> = {
            let node = stored
                .doc
                .tree
                .get(&node_id)
                .ok_or_else(|| OvpError::invalid("invalid HTML node handle"))?;
            node.element_children()
                .into_iter()
                .map(|c| {
                    let tag = c
                        .node_name()
                        .map(|s| s.to_ascii_lowercase())
                        .unwrap_or_default();
                    (c.id, tag)
                })
                .collect()
        };
        let mut out = Vec::with_capacity(raw_children.len());
        for (cid, tag) in raw_children {
            out.push((stored.intern(cid)?, tag));
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_queries_and_releases_by_call_scope() {
        let mut reg = HtmlRegistry::default();
        let (doc_id, root_handle, _) = reg
            .parse(
                "call-1",
                r#"<div class="list"><a href="/v/1">Movie <span>HD</span></a></div>"#,
            )
            .unwrap();
        let links = reg.select(doc_id, root_handle, ".list a").unwrap();
        assert_eq!(links.len(), 1);
        assert_eq!(links[0].1, "a");
        assert_eq!(
            reg.attr(doc_id, links[0].0, "href").unwrap().as_deref(),
            Some("/v/1")
        );
        assert_eq!(reg.text(doc_id, links[0].0).unwrap().trim(), "Movie HD");
        assert_eq!(reg.own_text(doc_id, links[0].0).unwrap().trim(), "Movie");

        reg.release_call("call-1");
        assert_eq!(reg.open_count(), 0);
        assert!(reg.select(doc_id, root_handle, "a").is_err());

        // Valid selector with zero matches must return empty vec, not an error.
        let (doc2, root2, _) = reg.parse("call-2", "<div><span>hi</span></div>").unwrap();
        assert!(reg.select(doc2, root2, "a.more").unwrap().is_empty());
        assert!(reg.select(doc2, root2, "div[[[bad").is_err());
        reg.release_call("call-2");
    }
}
