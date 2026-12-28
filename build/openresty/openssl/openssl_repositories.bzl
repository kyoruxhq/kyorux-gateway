"""A module defining the third party dependency OpenSSL"""

load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_archive")
load("@bazel_tools//tools/build_defs/repo:utils.bzl", "maybe")
load("@kong_bindings//:variables.bzl", "KONG_VAR")

def openssl_repositories():
    version = KONG_VAR["OPENSSL"]
    maybe(
        http_archive,
        name = "openssl",
        build_file = "//build/openresty/openssl:BUILD.bazel",
        sha256 = KONG_VAR["OPENSSL_SHA256"],
        strip_prefix = "openssl-" + version,
        urls = [
            "https://github.com/openssl/openssl/releases/download/openssl-" + version + "/openssl-" + version + ".tar.gz",
        ],
        # Kyorux: security fixes merged upstream after 3.5.10.
        patches = [
            "//build/openresty/openssl:patches/openssl-3.5.10_01-rfc3779.patch",
            "//build/openresty/openssl:patches/openssl-3.5.10_02-dtls.patch",
            "//build/openresty/openssl:patches/openssl-3.5.10_03-uri-constraints.patch",
            "//build/openresty/openssl:patches/openssl-3.5.10_04-psk-limit.patch",
            "//build/openresty/openssl:patches/openssl-3.5.10_05-early-data-cipher.patch",
            "//build/openresty/openssl:patches/openssl-3.5.10_06-ticket-alpn.patch",
            "//build/openresty/openssl:patches/openssl-3.5.10_07-ticket-age.patch",
        ],
        patch_args = ["-p1"],
    )
