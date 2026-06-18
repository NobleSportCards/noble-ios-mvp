# Codex Hooks

Reserved for local safety hooks. Hooks must block or warn on secret reads, destructive git operations, deploy/publish actions, and generated-cache persistence.

Do not bypass hook failures; treat them as safety signals.
