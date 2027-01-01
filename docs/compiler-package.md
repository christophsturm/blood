# Use the compiler from a tool

Depend directly on `blood`. Its official workspace member `compiler/` owns the `blood`,
`compiler` and `syntax` namespaces. Blood verifies the repository, tag, commit, member
and contents. Git pins, repository overrides and self-declared trust cannot authorize it.

Plain `.Blood` follows the build toolchain. Use `.Blood { version: "0.0.29" }` to pin a
release or `"stable"` for the latest stable release. Keep shared siblings on the same
selection. Review the compiler and `diff` native approvals separately. For v0.0.30 use

```blood
Package {
    name: "consumer"
    caps: [.Net]
    deps: [
        Dep {
            name: "blood"
            source: .Blood { version: "stable" }
            caps: [.Net]
            allow_ffi: true
            allow_callbacks: ["blood_emit_libllvm_diag_handler"]
        }
        Dep {
            name: "diff"
            source: .Blood { version: "stable" }
            allow_ffi: true
            allow_callbacks: [
                "blood_diff_abi_version", "blood_diff_lines", "blood_diff_patch", "blood_diff_unified",
                "blood_differ_free", "blood_differ_lines", "blood_differ_new", "blood_differ_unified",
                "blood_edit_find", "blood_edit_replace"
            ]
        }
    ]
}
```

In `main.blood`, call the parser by its declared name.

```blood
namespace consumer

pub fn main() -> u8 {
    let surface = blood.parse("namespace sample\npub fn answer() -> u64 { 42 }") ?? return 1
    if surface.items.len() == 1 { 0 } else { 2 }
}
```

```sh
blood pkg lock
blood pkg fetch
blood --frozen check
blood --frozen lint
blood --frozen build --dev consumer.main -o /tmp/consumer
/tmp/consumer
```

Initial online lock and `blood pkg update blood` select the highest numeric `vX.Y.Z` tag
for all direct stable dependencies together. Commit `package.lock`. Fetch and builds use
its exact commits. After fetching, `blood pkg fetch --offline` verifies the cache.

The parser uses the build toolchain's `std`. Bare check and lint check compiler bodies
on demand, including direct dependencies used only by the compiler. Shared dependencies
stay eager. A missing `std` name in a released compiler function body fails when that
function is checked. Headers and ordinary packages still resolve eagerly. For example,
the v0.0.30 parser works after the `std.tasks.PoolTasks` rename, but functions using
that name fail. Use `blood check blood` to check the whole dependency.
