use std::{cmp::Reverse, sync::Arc};

use nucleo_matcher::{
    Config, Matcher, Utf32Str,
    chars::{normalize, to_lower_case},
    pattern::{AtomKind, CaseMatching, Normalization, Pattern},
};

use crate::{
    Image,
    changes::ChangeSeq,
    error::{Result, ResultExt},
    store::{Query, Store},
};

#[derive(Clone)]
pub struct SearchQuery {
    tag_prefixes: Vec<String>,
    pattern: Pattern,
    caption_atoms: Vec<CaptionAtom>,
}

#[derive(Clone)]
struct CaptionAtom {
    needle: Vec<char>,
    positive: Option<Place>,
    negative: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Place {
    WordStart,
    Anywhere,
}

const MIN_CAPTION_NEEDLE: usize = 2;

impl SearchQuery {
    pub fn parse(input: &str) -> Self {
        let mut tag_prefixes = vec![];
        let mut words = vec![];
        for word in input.split_whitespace() {
            match word.strip_prefix('#') {
                Some("") => {}
                Some(tag) => tag_prefixes.push(tag.to_lowercase()),
                None => words.push(word),
            }
        }

        let pattern = Pattern::parse(&words.join(" "), CaseMatching::Smart, Normalization::Smart);
        let caption_atoms = pattern
            .atoms
            .iter()
            .map(|atom| {
                let needle: Vec<char> = atom.needle_text().chars().map(fold_char).collect();
                let consults = !needle.is_empty();
                CaptionAtom {
                    positive: match atom.kind {
                        _ if atom.negative || needle.len() < MIN_CAPTION_NEEDLE => None,
                        AtomKind::Fuzzy => Some(Place::WordStart),
                        AtomKind::Substring => Some(Place::Anywhere),
                        _ => None,
                    },
                    negative: atom.negative && atom.kind == AtomKind::Substring && consults,
                    needle,
                }
            })
            .collect();
        Self { tag_prefixes, pattern, caption_atoms }
    }

    fn is_empty(&self) -> bool {
        self.tag_prefixes.is_empty() && self.pattern.atoms.is_empty()
    }
}

#[derive(Debug)]
pub struct SearchResults {
    pub seq: ChangeSeq,
    pub hits: Vec<Hit>,
    pub coverage: Coverage,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Coverage {
    pub images: usize,
    pub unread: usize,
}

#[derive(Debug)]
pub struct Hit {
    image: Arc<Image>,
    snippet: Option<Snippet>,
}

impl Hit {
    pub fn image(&self) -> &Image {
        &self.image
    }

    pub fn snippet(&self) -> Option<&Snippet> {
        self.snippet.as_ref()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snippet {
    pub leading_cut: bool,
    pub segments: Vec<Segment>,
    pub trailing_cut: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Segment {
    pub text: String,
    pub matched: bool,
}

pub(crate) struct SearchIndex {
    seq: ChangeSeq,
    docs: Vec<Doc>,
    unread: usize,
}

struct Doc {
    image: Arc<Image>,
    meta: String,
    tags_lower: Vec<String>,
    caption: Vec<char>,
}

impl SearchIndex {
    pub(crate) fn build(seq: ChangeSeq, images: Vec<Image>) -> Self {
        let unread = images.iter().filter(|image| image.caption().is_none()).count();
        let docs = images
            .into_iter()
            .map(|image| {
                let meta = std::iter::once(image.name().as_str())
                    .chain(image.tags().iter().map(|t| t.as_str()))
                    .collect::<Vec<_>>()
                    .join(" ");
                let caption =
                    image.caption().map_or_else(Vec::new, |r| r.outcome().text().chars().map(fold_char).collect());
                let tags_lower = image.tags().iter().map(|t| t.as_str().to_lowercase()).collect();
                Doc { image: Arc::new(image), meta, tags_lower, caption }
            })
            .collect();
        Self { seq, docs, unread }
    }

    pub(crate) fn query(&self, query: &SearchQuery) -> SearchResults {
        let coverage = Coverage { images: self.docs.len(), unread: self.unread };
        if query.is_empty() {
            let hits = self.docs.iter().map(|doc| Hit { image: doc.image.clone(), snippet: None }).collect();
            return SearchResults { seq: self.seq, hits, coverage };
        }

        let mut matcher = Matcher::new(Config::DEFAULT);
        let mut buf = vec![];
        let mut scored: Vec<(usize, Scored)> = self
            .docs
            .iter()
            .enumerate()
            .filter_map(|(offset, doc)| score_doc(query, doc, &mut matcher, &mut buf).map(|s| (offset, s)))
            .collect();
        scored.sort_by_key(|(offset, s)| (s.caption_atoms, Reverse(s.score), *offset));

        let hits = scored
            .into_iter()
            .map(|(offset, scored)| {
                let doc = &self.docs[offset];
                let snippet = (scored.caption_atoms > 0).then(|| snippet(&original_chars(&doc.image), &scored.spans));
                Hit { image: doc.image.clone(), snippet }
            })
            .collect();
        SearchResults { seq: self.seq, hits, coverage }
    }
}

struct Scored {
    caption_atoms: u32,
    score: u32,
    spans: Vec<(usize, usize)>,
}

fn score_doc(query: &SearchQuery, doc: &Doc, matcher: &mut Matcher, buf: &mut Vec<char>) -> Option<Scored> {
    let has_tags = query.tag_prefixes.iter().all(|wanted| doc.tags_lower.iter().any(|tag| tag.starts_with(wanted)));
    if !has_tags {
        return None;
    }

    let mut scored = Scored { caption_atoms: 0, score: 0, spans: vec![] };
    if query.pattern.atoms.is_empty() {
        return Some(scored);
    }

    let meta = Utf32Str::new(&doc.meta, buf);
    for (atom, caption) in query.pattern.atoms.iter().zip(&query.caption_atoms) {
        let meta_score = atom.score(meta, matcher);
        if atom.negative {
            // nucleo says `None` when the negated text is in meta.
            if meta_score.is_none() || (caption.negative && contains(&doc.caption, &caption.needle)) {
                return None;
            }
        } else if let Some(s) = meta_score {
            scored.score += u32::from(s);
        } else {
            let place = caption.positive?;
            let found = find(&doc.caption, &caption.needle, place)?;
            scored.caption_atoms += 1;
            scored.score += found.tier as u32 * 100 + caption.needle.len().min(50) as u32;
            scored.spans.push((found.at, found.at + caption.needle.len()));
        }
    }
    Some(scored)
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Tier {
    Substring = 1,
    WordPrefix = 2,
    WholeWord = 3,
}

struct Found {
    tier: Tier,
    at: usize,
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric()
}

fn find(text: &[char], needle: &[char], place: Place) -> Option<Found> {
    let n = needle.len();
    if n == 0 || n > text.len() {
        return None;
    }
    let mut best: Option<Found> = None;
    for at in 0..=text.len() - n {
        if &text[at..at + n] != needle {
            continue;
        }
        let word_start = at == 0 || !is_word_char(text[at - 1]);
        if place == Place::WordStart && !word_start {
            continue;
        }
        let word_end = at + n == text.len() || !is_word_char(text[at + n]);
        let tier = match (word_start, word_end) {
            (true, true) => Tier::WholeWord,
            (true, false) => Tier::WordPrefix,
            _ => Tier::Substring,
        };
        if best.as_ref().is_none_or(|b| tier > b.tier) {
            if tier == Tier::WholeWord {
                return Some(Found { tier, at });
            }
            best = Some(Found { tier, at });
        }
    }
    best
}

fn contains(text: &[char], needle: &[char]) -> bool {
    needle.len() <= text.len() && text.windows(needle.len()).any(|w| w == needle)
}

fn fold_char(c: char) -> char {
    to_lower_case(normalize(c))
}

const SNIPPET_LEAD: usize = 24;
const SNIPPET_MAX: usize = 80;

fn original_chars(image: &Image) -> Vec<char> {
    image.caption().map_or_else(Vec::new, |r| r.outcome().text().chars().collect())
}

fn snippet(text: &[char], spans: &[(usize, usize)]) -> Snippet {
    let mut spans = spans.to_vec();
    spans.sort_unstable();
    let mut merged: Vec<(usize, usize)> = vec![];
    for (start, end) in spans {
        match merged.last_mut() {
            Some(last) if start <= last.1 => last.1 = last.1.max(end),
            _ => merged.push((start, end)),
        }
    }
    let first = merged.first().copied().unwrap_or((0, 0));

    let mut start = first.0.saturating_sub(SNIPPET_LEAD);
    if start > 0
        && text[start - 1] != ' '
        && let Some(space) = text[start..first.0].iter().position(|&c| c == ' ')
    {
        start += space + 1;
    }
    let mut end = (start + SNIPPET_MAX).max(first.1).min(text.len());
    if end < text.len()
        && text[end] != ' '
        && let Some(space) = text[first.1..end].iter().rposition(|&c| c == ' ')
    {
        end = first.1 + space;
    }

    let slice = |from: usize, to: usize| text[from..to].iter().collect::<String>();
    let mut segments = vec![];
    let mut cursor = start;
    for (from, to) in merged {
        let (from, to) = (from.max(start), to.min(end));
        if from >= to {
            continue;
        }
        if from > cursor {
            segments.push(Segment { text: slice(cursor, from), matched: false });
        }
        segments.push(Segment { text: slice(from, to), matched: true });
        cursor = to;
    }
    if cursor < end {
        segments.push(Segment { text: slice(cursor, end), matched: false });
    }
    Snippet { leading_cut: start > 0, segments, trailing_cut: end < text.len() }
}

pub(crate) struct SearchCache {
    current: tokio::sync::Mutex<Option<Arc<SearchIndex>>>,
}

impl SearchCache {
    pub(crate) fn new() -> Self {
        Self { current: tokio::sync::Mutex::new(None) }
    }

    pub(crate) async fn fresh(&self, store: &Store) -> Result<Arc<SearchIndex>> {
        let head = store.head_seq().await?;
        let mut current = self.current.lock().await;
        if let Some(index) = current.as_ref().filter(|index| index.seq >= head) {
            return Ok(index.clone());
        }
        let images = store.images(Query::default()).await?;
        let index = tokio::task::spawn_blocking(move || Arc::new(SearchIndex::build(head, images)))
            .await
            .internal("building the search index")?;
        *current = Some(index.clone());
        Ok(index)
    }
}

#[cfg(test)]
mod tests {
    use jiff::Timestamp;

    use super::*;
    use crate::{CaptionText, ImageHash, ImageName, Reading, Tag};

    fn image(n: usize, name: &str, tags: &[&str], caption: Option<&str>) -> Image {
        Image {
            hash: ImageHash::from_row(format!("{n:064x}")),
            name: ImageName::from_row(name.to_owned()),
            extension: "png".to_owned(),
            created_at: Timestamp::UNIX_EPOCH,
            tags: tags.iter().map(|t| Tag::from_row((*t).to_owned())).collect(),
            reading: caption.map(|text| Reading::Manual { outcome: CaptionText::normalize(text) }),
        }
    }

    fn run(query: &str, images: Vec<Image>) -> SearchResults {
        SearchIndex::build(ChangeSeq(0), images).query(&SearchQuery::parse(query))
    }

    fn matches(query: &str, name: &str, tags: &[&str], caption: Option<&str>) -> bool {
        !run(query, vec![image(1, name, tags, caption)]).hits.is_empty()
    }

    fn names(results: &SearchResults) -> Vec<&str> {
        results.hits.iter().map(|h| h.image().name().as_str()).collect()
    }

    fn order(query: &str, images: &[(&str, Option<&str>)]) -> Vec<String> {
        let images = images.iter().enumerate().map(|(i, (name, caption))| image(i, name, &[], *caption)).collect();
        names(&run(query, images)).into_iter().map(str::to_owned).collect()
    }

    #[test]
    fn empty_query_matches_everything() {
        assert!(SearchQuery::parse("").is_empty());
        assert!(SearchQuery::parse("  # ").is_empty());
        let results = run("", vec![image(1, "b", &[], None), image(2, "a", &[], Some("x"))]);
        assert_eq!(names(&results), ["b", "a"]);
        assert!(results.hits.iter().all(|h| h.snippet().is_none()));
        assert_eq!(results.coverage, Coverage { images: 2, unread: 1 });
        let images = vec![
            image(1, "a", &[], None),
            image(2, "b", &[], Some("")),
            image(3, "c", &[], Some("text")),
            image(4, "d", &[], None),
        ];
        assert_eq!(run("", images).coverage, Coverage { images: 4, unread: 2 }, "blank and unread are distinct");
    }

    #[test]
    fn fuzzy_matches_name() {
        assert!(matches("cat", "cat vibing", &[], None));
        assert!(matches("cvb", "cat vibing", &[], None));
        assert!(!matches("dog", "cat vibing", &[], None));
        assert!(matches("reaction", "cat vibing", &["reaction"], None));
        assert!(matches("#reaction cat", "cat vibing", &["reaction"], None));
        assert!(!matches("#reaction dog", "cat vibing", &["reaction"], None));
    }

    #[test]
    fn hash_words_filter_by_tag_prefix() {
        assert!(matches("#reac", "cat vibing", &["Reaction"], None));
        assert!(!matches("#reac", "cat vibing", &["music"], None));
        assert!(matches("#reac #mus", "cat vibing", &["reaction", "music"], None));
        assert!(!matches("#reac #mus", "cat vibing", &["reaction"], None));
    }

    #[test]
    fn smart_accents() {
        assert!(matches("cat", "Cat Jam", &[], None));
        assert!(!matches("Cat", "cat jam", &[], None));
        assert!(matches("Cat", "Cat jam", &[], None));
        assert!(matches("cafe", "café?", &[], None));
        assert!(!matches("café", "cafe", &[], None));
        assert!(matches("café", "café?", &[], None));
        assert!(matches("#cafe", "x", &["Cafe"], None));
        assert!(!matches("#café", "x", &["cafe"], None));
    }

    #[test]
    fn caption_words_find_the_image() {
        let boss = Some("WHEN THE BOSS WALKS IN");
        assert!(matches("boss", "office", &[], boss));
        assert!(matches("when the boss", "office", &[], boss));
        assert!(!matches("when the dog", "office", &[], boss));
        assert!(matches("office boss", "office", &[], boss));
        assert!(matches("^off boss", "office", &[], boss));
    }

    #[test]
    fn caption_ignores_case_and_accents() {
        assert!(matches("Boss", "office", &[], Some("WHEN THE BOSS WALKS IN")));
        assert!(matches("Cat", "cat jam", &[], Some("CAT")));
        assert!(matches("cafe", "morning", &[], Some("ÇA VA? CAFÉ TIME")));
        assert!(matches("café", "morning", &[], Some("ÇA VA? CAFÉ TIME")));
        assert!(matches("va?", "morning", &[], Some("ÇA VA? CAFÉ TIME")));
    }

    #[test]
    fn caption_fuzzy_is_a_word_prefix_never_a_subsequence() {
        let boss = Some("WHEN THE BOSS WALKS IN");
        assert!(matches("wal", "office", &[], boss));
        assert!(!matches("oss", "office", &[], boss));
        assert!(!matches("bss", "office", &[], boss));
        assert!(!matches("cj", "x", &[], Some("cat jam")));
        assert!(matches("cj", "cat jam", &[], Some("unrelated")));
        assert!(!matches("cat", "school", &[], Some("EDUCATION IS KEY")));
    }

    #[test]
    fn caption_substring_atoms_match_inside_words() {
        let boss = Some("WHEN THE BOSS WALKS IN");
        assert!(matches("'oss", "office", &[], boss));
        assert!(matches("'cat", "school", &[], Some("EDUCATION IS KEY")));
    }

    #[test]
    fn punctuation_breaks_words() {
        let xmen = Some("X-MEN ORIGINS");
        assert!(matches("men", "mutants", &[], xmen));
        assert!(matches("x-men", "mutants", &[], xmen));
        assert!(!matches("xmen", "mutants", &[], xmen));
    }

    #[test]
    fn anchors_ignore_the_caption() {
        let boss = Some("WHEN THE BOSS WALKS IN");
        assert!(!matches("^when", "office", &[], boss));
        assert!(!matches("in$", "office", &[], boss));
        assert!(!matches("^boss$", "office", &[], Some("boss")));
    }

    #[test]
    fn negation_also_excludes_caption_text() {
        let boss = Some("WHEN THE BOSS WALKS IN");
        assert!(!matches("!boss", "office", &[], boss));
        assert!(!matches("!BOSS", "office", &[], boss));
        assert!(matches("!dog", "office", &[], boss));
        assert!(matches("!boss", "office", &[], None));
        assert!(!matches("moon !wojak", "moon", &[], Some("the wojak moon")));
        assert!(matches("moon !wojak", "moon", &[], Some("the big moon")));
        assert!(matches("!^wojak", "moon", &[], Some("wojak")));
    }

    #[test]
    fn short_needles_skip_the_caption() {
        assert!(!matches("t", "x", &[], Some("don't")));
        assert!(!matches("'t", "x", &[], Some("tt")));
        assert!(matches("to", "x", &[], Some("tt to")));
    }

    #[test]
    fn unread_and_blank_captions_never_match() {
        assert!(!matches("landscape sky", "landscape", &[], Some("")));
        assert!(!matches("landscape sky", "landscape", &[], None));
        assert!(matches("landscape", "landscape", &[], None));
    }

    #[test]
    fn name_hits_outrank_caption_hits_whatever_the_library_order() {
        let got = order("boss", &[("office", Some("THE BOSS IS HERE")), ("boss baby", None)]);
        assert_eq!(got, ["boss baby", "office"]);
    }

    #[test]
    fn fewer_caption_atoms_rank_first() {
        let got =
            order("boss here", &[("office", Some("BOSS IS HERE")), ("boss", Some("HERE WE GO")), ("boss here", None)]);
        assert_eq!(got, ["boss here", "boss", "office"]);
    }

    #[test]
    fn caption_ties_keep_library_order() {
        assert_eq!(order("boss", &[("zeta", Some("BOSS TWO")), ("alpha", Some("BOSS ONE"))]), ["zeta", "alpha"]);
    }

    #[test]
    fn within_the_caption_tier_whole_words_beat_prefixes_beat_substrings() {
        let got =
            order("'moon", &[("a", Some("honeymoon")), ("b", Some("moonlight")), ("c", Some("full moon tonight"))]);
        assert_eq!(got, ["c", "b", "a"]);
    }

    #[test]
    fn atoms_split_across_fields() {
        let results = run("cat moon", vec![image(1, "cat jam", &[], Some("WHEN THE MOON HITS"))]);
        assert_eq!(names(&results), ["cat jam"]);
        let snippet = results.hits[0].snippet().expect("the caption took part");
        assert_eq!(
            snippet.segments.iter().filter(|s| s.matched).map(|s| s.text.as_str()).collect::<Vec<_>>(),
            ["MOON"]
        );
    }

    #[test]
    fn a_meta_match_has_no_snippet() {
        let results = run("moon", vec![image(1, "moon", &[], Some("the moon"))]);
        assert!(results.hits[0].snippet().is_none());
    }

    #[test]
    fn snippets_mark_matches_and_report_cuts() {
        let caption = format!("{} needle {}", "lorem ipsum ".repeat(12), "dolor sit ".repeat(12));
        let results = run("needle", vec![image(1, "x", &[], Some(&caption))]);
        let s = results.hits[0].snippet().unwrap();
        assert!(s.leading_cut && s.trailing_cut);
        let joined: String = s.segments.iter().map(|seg| seg.text.as_str()).collect();
        assert!(joined.len() <= SNIPPET_MAX + 10, "{joined:?}");
        assert!(CaptionText::normalize(&caption).text().contains(&joined), "contiguous slice of the caption");
        assert!(!joined.starts_with(' ') && !joined.ends_with(' '));
        let matched: Vec<_> = s.segments.iter().filter(|seg| seg.matched).map(|seg| seg.text.as_str()).collect();
        assert_eq!(matched, ["needle"]);

        let short = run("needle", vec![image(1, "x", &[], Some("a needle here"))]);
        let s = short.hits[0].snippet().unwrap();
        assert!(!s.leading_cut && !s.trailing_cut);
        assert_eq!(
            s.segments,
            [
                Segment { text: "a ".into(), matched: false },
                Segment { text: "needle".into(), matched: true },
                Segment { text: " here".into(), matched: false },
            ]
        );
    }

    #[test]
    fn snippets_handle_multibyte_text() {
        let caption = format!("{} ÇA VA? CAFÉ TIME {}", "éé ".repeat(30), "ñandú ".repeat(30));
        let results = run("café", vec![image(1, "x", &[], Some(&caption))]);
        let s = results.hits[0].snippet().unwrap();
        let matched: Vec<_> = s.segments.iter().filter(|seg| seg.matched).map(|seg| seg.text.as_str()).collect();
        assert_eq!(matched, ["CAFÉ"], "highlights the original text, not the folded one");
    }

    #[test]
    fn two_atoms_in_one_word_merge_into_one_segment() {
        let results = run("'moon 'moonlight", vec![image(1, "x", &[], Some("a moonlight b"))]);
        let s = results.hits[0].snippet().unwrap();
        let matched: Vec<_> = s.segments.iter().filter(|seg| seg.matched).map(|seg| seg.text.as_str()).collect();
        assert_eq!(matched, ["moonlight"]);
    }
}
