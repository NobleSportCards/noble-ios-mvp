# Secure Scripts

Workspace-safe wrappers that use credentials by opaque reference belong here.

Rules:

- no embedded secrets;
- default to read-only;
- require explicit apply flags for mutation;
- print labels and paths, never secret values.
