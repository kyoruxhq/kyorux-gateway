"""A module defining the dependency atc-router"""

load("@kong_bindings//:variables.bzl", "KONG_VAR")
load("//build:build_system.bzl", "git_or_local_repository")

def atc_router_repositories():
    git_or_local_repository(
        name = "atc_router",
        branch = KONG_VAR["ATC_ROUTER"],
        remote = "https://github.com/Kong/atc-router",
        build_file = "//build/openresty/atc_router:BUILD.atc_router.bazel",
        # Kyorux: accept `not` + any whitespace + `in` (as the grammar does)
        # and never let a panic unwind across the FFI boundary.
        patches = ["//build/openresty/atc_router:patches/atc_router-1.6.2_01-not-in-whitespace.patch"],
        patch_args = ["-p1"],
    )
