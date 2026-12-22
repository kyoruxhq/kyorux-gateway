# Vendored Helm charts

This directory is the unpacked Kong ingress 0.24.0 release archive, with
license and origin information added. The upstream chart files are preserved.

- Chart repository: https://charts.konghq.com
- Release archive: https://github.com/Kong/charts/releases/download/ingress-0.24.0/ingress-0.24.0.tgz
- Version: 0.24.0
- SHA-256: `670053e7ae58f0b09951f9edc3ab4dea6cab59c970efb6080b3082f63b4fc1f2`
  (matched against the chart repository index).

The archive includes all of these unpacked dependencies. Its SHA-256 covers
their contents as well:

| Chart | Version | Origin |
| --- | --- | --- |
| Kong (controller and gateway aliases) | 3.2.0 | https://charts.konghq.com |
| Bitnami PostgreSQL | 11.9.13 | https://charts.bitnami.com/bitnami |
| Bitnami Common | 2.0.4 | https://charts.bitnami.com/bitnami |

All four charts are licensed under Apache License 2.0. The archive omits
standalone license files, so the Kong repository licenses from the
[ingress-0.24.0](https://github.com/Kong/charts/blob/ingress-0.24.0/LICENSE)
and [kong-3.2.0](https://github.com/Kong/charts/blob/kong-3.2.0/LICENSE)
tags are included here and in the Kong subchart respectively. The Bitnami
charts retain their README copyright notices and include the
[upstream license notice](https://github.com/bitnami/charts/blob/c6076945ecc47791d82e545a20ef690dd93ff662/LICENSE.md)
(Copyright 2022 Bitnami) and the [full Apache 2.0 text](https://www.apache.org/licenses/LICENSE-2.0.txt).

For an update, verify the new release archive against the upstream index,
replace the complete vendored tree, preserve its license notices, update this
record and the parent dependency version, and regenerate the parent Chart.lock
with `helm dependency update --skip-refresh charts/kyorux`. Run the chart CI
checks before releasing. Nested Chart.yaml and Chart.lock files record the
upstream dependency metadata. Building the parent uses the included charts.
