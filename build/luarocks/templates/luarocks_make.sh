#!/bin/bash -e

# template variables starts
luarocks_exec="{{@@luarocks//:luarocks_exec}}"
# template variables ends

if [[ "$OSTYPE" == "darwin"* ]]; then
    export DEVELOPER_DIR=$(xcode-select -p)
    export SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
fi
mkdir -p $(dirname $@)
# lyaml needs this and doesn't honor --no-doc
# the alternate will populate a non-existent HOME
# env var just to let ldoc happy
# alias LDOC command to true(1) command
export LDOC=true

$luarocks_exec make --no-doc 2>&1 >$@.tmp

# Kyorux: lua-resty-gcp pins lua-resty-jwt 0.2.3, and the rockspec adds 0.4.0
# for kyorux-oidc (#182). Both install the same modules and 0.4.0 is the one
# deployed; remove the older copy so it is not shipped (0.2.3 is affected by
# the advisories 0.4.0 fixes).
if $luarocks_exec list --porcelain lua-resty-jwt 0.2.3 | grep -q .; then
    $luarocks_exec remove --force lua-resty-jwt 0.2.3 2>&1 >>$@.tmp
fi

# only generate the output when the command succeeds
mv $@.tmp $@