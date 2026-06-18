# Noble Agent Docs

Camada curta de navegação para agentes. Use estes arquivos para escolher o menor conjunto útil de contexto antes de abrir docs longos ou código.

## Ordem Recomendada

1. `AGENTS.md`
2. `noble-vault/00-System/Agent Operating Manual.md`
3. `agent-docs/repo-map.yaml`
4. `agent-docs/capture-3d-current-state.md`
5. `agent-docs/dataset-model-map.md`
6. Busca FTS no vault:

```bash
python3 scripts/ai-tooling/obsidian_fts.py recall "capture 3d segmentation" --limit 12 --format json
```

## Escopo

Este workspace cobre o app iOS Noble e seus artefatos de captura/ML associados. O dataset principal de treinamento fica fora do repo, em `/Users/larissamiyoshi/Downloads/NobleYOLOCardDataset_20260616`, para evitar duplicação de milhares de imagens e pesos.
