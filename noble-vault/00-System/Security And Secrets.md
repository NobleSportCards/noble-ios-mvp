---
type: checklist
domain: security
status: active
sensitivity: internal
source_path: AGENTS.md
owner: Noble
last_verified: 2026-06-18
aliases: [secrets policy]
tags: [security, secrets]
---

# Security And Secrets

## Off-Limits Paths

- `Config/Secrets.xcconfig`
- `.env*`
- `.secrets/`
- API key files, token caches, private keys, certificates, cloud credentials.

## Allowed References

- `secret-label:roboflow-api-key`
- `secret-label:ximilar-api-key`
- `Config/Secrets.example.xcconfig` for placeholder names only.

## Indexing Rule

The FTS index must exclude secret-like paths and values. If a note needs to mention a credential, store only the purpose label and where the human can configure it.
