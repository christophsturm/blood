# tree_sitter

An incremental GLR parser runtime for Tree-sitter ABI 13/14/15 `.bstb` v2 tables, building full concrete syntax trees for navigation, folding, structural editing, and syntax highlighting. Complements `pkg/syntax`, which is a lightweight, zero-allocation, line-oriented lexer for fast coloring without a tree.

**Status:** `alpha` · `deps: []` · zero `unsafe` · zero FFI · parsing and `query_new_with_key` are pure; `query_new` needs `std.sys.Random`

## Quick start

```blood
fn parse_and_edit(table_bytes: [u8], old_src: [u8], new_src: [u8]) -> std.bytes.Bytes fails { tree_sitter.BadTable } {
    let lang = tree_sitter.load_language(table_bytes)?
    let p = tree_sitter.parser_new()
    let _ = tree_sitter.parser_set_scanner(mut p, lang)

    let tree = tree_sitter.parse_fresh(mut p, lang, old_src)
    let old_root = tree_sitter.tree_root(tree) ?? return std.bytes.Bytes.new()

    let edit = tree_sitter.InputEdit {
        start_byte: 4,
        old_end_byte: 5,
        new_end_byte: 7,
        start_point: tree_sitter.point_for_offset(old_src, 4),
        old_end_point: tree_sitter.point_for_offset(old_src, 5),
        new_end_point: tree_sitter.point_for_offset(new_src, 7),
    }
    let edited = tree_sitter.parser_edit_tree(mut p, mut tree, old_root, edit)
    // Persistent COW reparse keeps `old_root` intact in `tree`; use `parse_incremental`
    // instead when you no longer need prior snapshots and want suffix compaction.
    let new_root = tree_sitter.parse_incremental_from(mut p, mut tree, lang, new_src, edited)

    let out = std.bytes.Bytes.with_capacity(256)
    tree_sitter.write_sexp(tree, lang, mut out, .Some(new_root))
    out
}
```

## Supported vs Missing

| Area | Status | Notes |
|---|---|---|
| Full GLR split and merge | Supported | Flat deterministic stack (`det_stack`) promotes lazily to an arena-indexed GSS on shift/reduce or reduce/reduce conflicts and demotes once versions merge. |
| Dynamic precedence | Supported | Signed `i16` per-action `dynamic_precedence` with sparse parallel storage when a grammar uses it. |
| Tree-sitter ABI 13, 14 & 15 tables | Supported | Compact `.bstb` v2 binary loader (`load_language`) with dense expansion under `DENSE_TABLE_LIMIT` and `small_parse_table` fallback. |
| Load-time & parse-time hardening | Supported | `MAX_LARGE_TABLE_CELLS` (16M) cap, incremental RLE decode with expansion-bound check, `O(n)` prefix-sum Unicode range and `small_parse_table` validation, zero-width step progress guards (`MAX_ZERO_WIDTH_STEPS = 4096`), per-round GLR caps (`MAX_ROUND_ZERO_WIDTH_STEPS = 45,056`, and `MAX_ROUND_AUX_WORK = 262,144` once `round_halts > MAX_LIVE_VERSIONS` = 11) that pause remaining active heads, and eager removal of halted GLR heads. |
| Keyword lexing & reserved words | Supported | `keyword_capture_token` extraction, `keyword_lex` DFA, and ABI 15 `reserved_word_set_id` filtering. |
| `Point` (`TSPoint`) tracking | Supported | 32-byte `Node` with inline sparse `PointExtent` (zero overhead for single-line nodes), `point_add`/`point_sub`/`point_sat_sub`/`point_for_offset`, and `write_points_root`. |
| Persistent COW edits & reuse | Supported | `parser_edit_tree` clones only the edited spine; `parse_incremental_from` preserves prior roots, while `parse_incremental` compacts live suffixes. Day-Stout-Warren balancing keeps repetition spines balanced. |
| External scanner interface | Supported | `ExtScanner` dispatch with per-node serialized state across GLR forks, reuse, and compaction. A caller registers its own scanner with `parser_set_custom_scanner`. |
| Tables from `parser.c` | Supported | `bstb_from_parser_c` reads the tables and both lexer functions out of a generated ABI 14/15 `src/parser.c` (tree-sitter 0.22 and later) and writes the `.bstb` v2 bytes. |
| Upstream grammar parity | Supported | Verified byte-identical S-expressions against `libtree-sitter` on JSON (ABI 14), regex (ABI 15), C (ABI 15), and JavaScript (ABI 15). |
| `TSQuery` engine | Supported | Iterative `.scm` query compiler (`query_new` keyed via `std.sys.Random`, plus pure deterministic `query_new_with_key` taking a `std.crypto.SipKey`) and lazy `QueryCursor` matcher (`query_cursor_next_match` / `query_cursor_next_capture`) with explicit depth/table/match limits, byte/point/containing ranges, `query_disable_pattern` / `query_disable_capture`, and zero-dep predicate evaluation (`query_eval_predicates`, with caller-supplied `TextMatcher` and `PropertyProvider` hooks for regex and property predicates). |
| Minimum-cost error recovery | Missing | Uses deterministic panic-mode fallback rather than full minimum-cost repair. |
| Non-contiguous included ranges | Missing | Parses a single contiguous byte slice (`[u8]`). |
| UTF-16 input | Missing | Expects UTF-8 byte slices. |
| Bundled external scanners beyond JS | Missing | Only the pure-Blood JavaScript scanner is bundled; for other grammars `parser_set_scanner` returns `false` and the caller registers a scanner of its own. |
| Grammar compilation | Missing | A `grammar.js` is not compiled here: `tree-sitter generate` writes the `parser.c` that `bstb_from_parser_c` reads. |

## Your own grammar

`bstb_from_parser_c` builds the table from the `src/parser.c` that `tree-sitter generate` writes, so a
grammar (a fork included) needs no C toolchain. A grammar with a `src/scanner.c` needs that scanner
written in Blood: one function, registered with `parser_set_custom_scanner`. It reads the lexer through
`ext_lookahead`, `ext_advance`, `ext_mark_end`, `ext_eof` and `ext_set_symbol`, as a C scanner reads
`TSLexer`, and keeps what the C scanner would `serialize` in the bytes it is handed.

```blood
/// `externals: $ => [$.raw_text]`: everything up to the next `>`.
fn scan(mut _state: Vec<u8>, mut lex: tree_sitter.ExtLexer, src: [u8], valid: [u8]) -> bool {
    if valid[0] == 0 || tree_sitter.ext_eof(lex) { return false }
    while !tree_sitter.ext_eof(lex) && tree_sitter.ext_lookahead(lex) != '>' {
        tree_sitter.ext_advance(mut lex, src, false)
    }
    tree_sitter.ext_set_symbol(mut lex, 0)
    true
}

fn parse(parser_c: [u8], src: [u8]) -> tree_sitter.Tree fails { tree_sitter.BadParserC, tree_sitter.BadTable } {
    let table = tree_sitter.bstb_from_parser_c(parser_c)?
    let lang = tree_sitter.load_language(table.view_of())?
    let p = tree_sitter.parser_new()
    tree_sitter.parser_set_custom_scanner(mut p, scan)
    tree_sitter.parse_fresh(mut p, lang, src)
}
```

Nothing here reads a file or calls C, so a test that parses with its own grammar and scanner stays in
the pure tier. [`apps/ts-corpus`](../../apps/ts-corpus/) runs a grammar's `test/corpus` this way and
holds scanners for Rust, TypeScript, Kotlin, Swift and Blood's own grammar to port from.

## Choosing between `pkg/tree_sitter` and `pkg/syntax`

Use `pkg/tree_sitter` when you need a concrete syntax tree, named/field-indexed nodes, incremental reparsing after edits, code folding, or structural navigation. Use `pkg/syntax` when you only need fast, single-pass, line-oriented token tones for display.
