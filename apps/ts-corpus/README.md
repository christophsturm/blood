# ts-corpus

Runs a Tree-sitter grammar's own `test/corpus` cases through [`pkg/tree_sitter`](../../pkg/tree_sitter/),
with no C toolchain: the table is built from the grammar's generated `src/parser.c`, and the grammar's
external scanner is one written in Blood.

```sh
blood build ts_corpus.main -o ts-corpus
ts-corpus --grammar path/to/tree-sitter-rust                   # every case under test/corpus
ts-corpus --grammar path/to/tree-sitter-rust --show --filter x # failing cases, expected and actual tree
ts-corpus --grammar path/to/typescript/tsx --corpus path/to/test/corpus
ts-corpus --grammar path/to/tree-sitter-go --parse main.go     # one file's tree, as `ts_node_string` prints it
ts-corpus --grammar path/to/tree-sitter-go --bstb go.bstb      # also keep the table
```

It exits 0 when every case matches, 1 when one differs, and 2 when the grammar cannot be read. A case
compares as `tree-sitter test` compares it: whitespace and comments in the expected tree are ignored,
field names count only when the expected tree has some, `:skip` cases are skipped, `:error` cases
need only an error, and `:language(name)` keeps a case to that grammar.

## Scanners

A grammar without external tokens needs nothing more. For one with a `src/scanner.c`, the scanner is
ported to Blood and registered by grammar name in `scan/registry.blood`:

| Grammar | Scanner |
|---|---|
| `rust` | `scan/rust.blood` |
| `typescript`, `tsx` | `scan/typescript.blood` |
| `kotlin` | `scan/kotlin.blood` |
| `swift` | `scan/swift.blood` |
| `blood` | `scan/blood.blood` |

Each follows its C original function by function. Where they differ: C's `iswspace`, `iswalpha` and
`iswdigit` answer for ASCII only here, as in the "C" locale.

## Limits

Cases whose source has syntax errors can differ from `libtree-sitter`: the package recovers from an
error by a simpler rule than Tree-sitter's minimum-cost repair, so the error nodes land elsewhere.
