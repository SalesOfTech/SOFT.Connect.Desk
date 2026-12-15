# SOFT.Connect.Desk

Branded self-hosted remote support client by **Sales Of Tech**.

Development base: RustDesk **1.5.5** (`c8fcee54`). The branded version is
`1.5.5-soft.1` (Flutter build 73).

- Product: **SOFT.Connect.Desk**
- Website: <https://connect.salesof.tech>
- Download page: <https://desk.salesof.tech>
- Release platforms: Windows x64/ARM64 and macOS x64/ARM64
- Server order: `desk.salesof.tech`, `95.105.66.180`, `desk.salesoftech.com`

## Client roles

- **Support** — customer client. Incoming connections are enabled; the customer
  confirms each session unless unattended access is configured with a password.
- **Operator** — full client for Sales Of Tech specialists. It can initiate and
  receive connections.

The roles are selected at compile time with the mutually exclusive Cargo features
`soft-connect-support` and `soft-connect-operator`.

## GitHub Actions

Run **Build SOFT.Connect.Desk** from the Actions tab and select:

- role: `support`, `operator`, or `all`;
- platform: `windows`, `macos`, or `all`.

Tag builds (`v*`) build both Support and Operator clients. macOS DMGs are ad-hoc
signed and not notarized. See the [macOS first-launch instructions](docs/release-1.5.3.md#установка-на-macos)
for the per-app approval when macOS cannot verify the developer.

## License and upstream

This project is distributed under the GNU Affero General Public License v3.0.
It is a branded derivative of the RustDesk open-source project. Copyright and
license notices from upstream and third-party components are retained.

The original upstream README is preserved at
[`docs/UPSTREAM-README.md`](docs/UPSTREAM-README.md).
