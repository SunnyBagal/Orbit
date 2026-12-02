#!/usr/bin/env python3
"""Keep-list pruner for Packages/ClipCore/.build.

Turns cache hygiene into a strict allow-list: keeps ONLY third-party dependency
sources/metadata and GRDB compiled dependency artifacts + SDK/SwiftBuild caches.
Deletes every local package target, product, test bundle, PIF manifest, and any
unknown `.build` layout (including any target or test target added in the future),
so local sources and tests are always compiled fresh from the checked-out tree.
"""
import argparse
import os
import shutil
import sys

KEEP_TOP = {"checkouts", "repositories", "artifacts", "workspace-state.json", "out"}
KEEP_OUT = {
    "SDKStatCaches.noindex",
    "SDKExplicitPrecompiledModules",
    "ModuleCache.noindex",
    "CompilationCache.noindex",
    "PCH",
    "Intermediates.noindex",
    "Products",
}
KEEP_INTERMEDIATES = {
    "GRDB.build",
    "XCBuildData",
    "ExplicitPrecompiledModules",
    "SwiftExplicitPrecompiledModules",
    "GeneratedModuleMaps",
}
DEP_PREFIXES = ("GRDB", "libGRDB")


def _remove(path: str) -> None:
    if os.path.islink(path) or not os.path.isdir(path):
        os.unlink(path)
    else:
        shutil.rmtree(path)


def _prune_dir(directory: str, keep_predicate) -> int:
    if not os.path.isdir(directory) or os.path.islink(directory):
        return 0
    removed = 0
    for entry in os.listdir(directory):
        if not keep_predicate(entry):
            _remove(os.path.join(directory, entry))
            removed += 1
    return removed


def prune_build_cache(build_dir: str) -> int:
    if not os.path.isdir(build_dir):
        return 0
    removed = _prune_dir(build_dir, lambda e: e in KEEP_TOP)

    out_dir = os.path.join(build_dir, "out")
    removed += _prune_dir(out_dir, lambda e: e in KEEP_OUT)

    inter_dir = os.path.join(out_dir, "Intermediates.noindex")
    removed += _prune_dir(inter_dir, lambda e: e in KEEP_INTERMEDIATES)

    gmm_dir = os.path.join(inter_dir, "GeneratedModuleMaps")
    removed += _prune_dir(gmm_dir, lambda e: e.startswith(DEP_PREFIXES))

    products_dir = os.path.join(out_dir, "Products")
    if os.path.isdir(products_dir) and not os.path.islink(products_dir):
        for cfg in os.listdir(products_dir):
            cfg_path = os.path.join(products_dir, cfg)
            if os.path.islink(cfg_path) or not os.path.isdir(cfg_path):
                _remove(cfg_path)
                removed += 1
            else:
                removed += _prune_dir(cfg_path, lambda e: e.startswith(DEP_PREFIXES))

    return removed


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("build_dir", help="Path to Packages/ClipCore/.build")
    args = parser.parse_args()
    removed = prune_build_cache(args.build_dir)
    print(f"prune-build-cache: removed {removed} non-dependency entries from {args.build_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
