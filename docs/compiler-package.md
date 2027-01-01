# Use the compiler from a tool

Declare a direct `.Blood` dependency named `blood`. The release workspace maps that name
to `compiler/`. It owns the `blood`, `compiler` and `syntax` namespaces. The loader requires
the official repository, the active release tag, its verified commit and workspace member,
and matching package contents. A Git pin, a mirror override or a manifest's `trust` claim
cannot substitute for that release.

The compiler requires `.Net` and exports an LLVM diagnostic callback. It uses the Blood API
of `diff`, which exports its own native callbacks. Review both sets of exports and approve
them separately. The compiler's edge to `diff` stays free of FFI. For v0.0.30 the manifest is

```blood
Package {
    name: "consumer"
    caps: [.Net]
    deps: [
        Dep {
            name: "blood"
            source: .Blood
            caps: [.Net]
            allow_ffi: true
            allow_callbacks: ["blood_emit_libllvm_diag_handler"]
        }
        Dep {
            name: "diff"
            source: .Blood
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
blood --frozen build --dev consumer.main -o /tmp/consumer
/tmp/consumer
```

Use the matching release of `std`. A development build can have a newer `std.meta` model
than the released compiler understands. Keep shared siblings on that same release and
remove any transitive grant for a package you now approve directly.
