# Search

`Library::search` is the one search engine. The TUI calls it in-process and
`kura-server` exposes it as `GET /search`, so every client ranks the same way.

## What is searched

Each image has two fields, and each field has its own matching rules.

- **meta** is `name + " " + tags.join(" ")`. nucleo matches it with fzf syntax,
  smart case and smart accents. `#word` keeps images with a tag that starts
  with `word`, ignoring case. A query that only touches meta behaves the way
  search did before captions existed.
- **caption** is the effective caption, folded to lowercase with accents
  stripped, one character for one character. OCR casing is unreliable, so
  captions ignore smart case and smart accents.

## How captions join the match

The caption is never appended to the nucleo haystack. Matching is AND across
words, which nucleo calls atoms, and a different field can satisfy each atom.

- Meta satisfies a fuzzy atom through nucleo. Otherwise the caption satisfies
  it when the atom is a prefix of some caption word. The caption never matches
  as a fuzzy subsequence, because long text contains almost any subsequence.
- Meta satisfies a `'substring` atom, or else the caption does when the text
  appears anywhere in it.
- The caption ignores needles shorter than `MIN_CAPTION_NEEDLE`
  (`kura-core/src/search.rs`).
- `^prefix`, `suffix$` and `^exact$` atoms look at meta only.
- A `!word` atom rejects an image whose meta matches it or whose caption
  contains it. Anchored negatives look at meta only.

## Ranking

Results sort by three keys:

1. How many atoms needed the caption, fewest first. So a name or tag hit
   always beats a caption-only hit, and nucleo's scores never mix with the
   caption's.
2. The score, highest first. It adds the nucleo score of the meta atoms to a
   caption score that ranks a whole word, then a word prefix, then a substring.
3. The library's newest-first order, for ties.
