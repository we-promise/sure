# Sure Finance for self-hosting

A Docker-first fork of [Sure Finance](https://github.com/we-promise/sure), originally based on Maybe Finance. Use it to track accounts, spending, budgets and investments with manual entry and CSV or PDF imports.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-dark.webp">
  <img alt="The Sure dashboard in two columns (cashflow, net worth, spending and outflows) beside the AI assistant answering a question about savings" src="docs/screenshots/dashboard-light.webp">
</picture>

## Run with Docker

Use the [Docker hosting guide](docs/hosting/docker.md) to configure Compose, PostgreSQL and Redis. The Compose examples use `ghcr.io/giacomoplos/sure:latest` by default. Set `SURE_IMAGE` if you publish under another GitHub owner.

The [publish workflow](.github/workflows/publish.yml) builds for Linux AMD64 and ARM64. A push to `main` publishes `latest` and `sha-<commit>`. A `v*` Git tag publishes `<version>` without the leading `v`, along with `sha-<commit>`. Set `SURE_IMAGE_TAG` to pin an image.

Use a browser, the mobile app or a client that connects to the HTTP or MCP API. See [Sure clients](docs/clients.md).

Langfuse tracing is off by default. To enable it, set `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY` and `LANGFUSE_HOST` for your own Langfuse server. See [Langfuse setup](docs/hosting/langfuse.md).

## Local Development Setup

**If you are trying to _self-host_ the app, [read this guide to get started](docs/hosting/docker.md).**

The instructions below are for developers to get started with contributing to the app.

### Requirements

- See `.ruby-version` file for required Ruby version
- PostgreSQL >9.3 (latest stable version recommended)
- Redis > 5.4 (latest stable version recommended)

### Getting Started
```sh
cd sure
cp .env.local.example .env.local
bin/setup
bin/dev

# Optionally, load demo data
rake demo_data:default
```

Visit http://localhost:3000 to view the app.

If you loaded the optional demo data, log in with these credentials:

- Email: `user@example.com`
- Password: `Password1!`

For further instructions, see guides below.

### Setup Guides

- [Mac dev setup](https://github.com/we-promise/sure/wiki/Mac-Dev-Setup-Guide)
- [Linux dev setup](https://github.com/we-promise/sure/wiki/Linux-Dev-Setup-Guide)
- [Windows dev setup](https://github.com/we-promise/sure/wiki/Windows-Dev-Setup-Guide)
- Dev containers - visit [this guide](https://code.visualstudio.com/docs/devcontainers/containers)

## License and attribution

This fork is based on Sure and Maybe Finance and is unaffiliated with Maybe Finance Inc. The project is distributed under the [AGPLv3 license](LICENSE). "Maybe" is a trademark of Maybe Finance Inc.
