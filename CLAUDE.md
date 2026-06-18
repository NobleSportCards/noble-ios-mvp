# CLAUDE.md — Noble Innovations iOS

> Shared agent rules now live in `AGENTS.md`. Claude should read `AGENTS.md`
> first, then use this file as Noble-specific legacy/project context.
> Durable memory and task routing live in `noble-vault/`.

App iOS (SwiftUI, iOS 26, Liquid Glass) para colecionadores de sports cards: scanner que transforma o card físico em asset 3D interativo + coleção/showcase. Hoje é protótipo de alta fidelidade: **tudo é mock exceto a captura de câmera**; a missão atual é tornar o scanner 100% real.

## Leia antes de qualquer trabalho

1. **`docs/plano-de-desenvolvimento.md`** — plano canônico: decisões travadas (D1–D6), sprint atual (§3 Status), specs por componente, critérios de aceite. Em conflito entre docs, ele vence.
2. `docs/scanner-3d-analise-e-roadmap.md` — análise técnica/mercado que fundamenta o plano.
3. `docs/estudo-monetizacao-saas.md` — modelo de monetização (implementação só na S7).

## Decisões travadas (não reabrir sem pedido explícito do Ryan)

- **D1**: Render = Three.js **bundlado localmente** (nunca CDN); RealityKit só na v2.
- **D2**: Identificação = **Ximilar** (`sport_id`), atrás do protocolo `CardIdentificationService`.
- **D3**: v1 = **apenas sports cards** (sem Pokémon/MTG/TCG).
- **D4**: Preço sempre **transparente**: range + comps visíveis com fonte/data; nunca número sem origem; sem dados suficientes ⇒ dizer "not enough data", nunca inventar.
- **D5**: "3D" = **2.5D PBR** (captura impecável + render sintético). NÃO implementar fotogrametria/gaussian splatting.
- **D6**: Freemium; paywall **nunca** em features de rede (postar/seguir/ver); só em valor privado (cap de coleção, marca d'água, foils premium).

## Regras operacionais

- **Captura exige device físico** — câmera não funciona no simulador. Não marcar trabalho de captura como verificado só com build no simulador.
- O design system (`NobleApp/DesignSystem/`) e as telas mock (Feed/Marketplace/Live/Activity) são o diferencial visual — **não degradar nem "simplificar"**. Novas UIs usam os tokens/componentes existentes (Druk via `DisplayText`, `nobleOrange`, haptics etc.).
- `CardMock` continua alimentando conteúdo mock; a coleção real do usuário usa `CardEntity` (SwiftData) + imagens em disco. Não misturar.
- Segredos (ex.: `XIMILAR_API_KEY`) em xcconfig local **fora do git**; nunca commitar keys.
- Sem novas dependências de rede em tempo de render; o viewer funciona offline.
- Viewer 3D: 1 instância, só na tela de detalhe; feed/grid usam imagem estática.
- Ao concluir/alterar escopo: atualizar §3 Status e §12 Changelog do plano.
- Idioma: docs em PT-BR; código, comentários e strings de UI em inglês (US).

## Build e projeto

- Projeto gerado por **XcodeGen**: `project.yml` é a fonte de verdade; após adicionar arquivos/recursos, rodar `xcodegen generate` (o `Noble.xcodeproj` é derivado).
- Formatação: `swiftformat .` (config `.swiftformat` na raiz).
- Build CLI: `xcodebuild -project Noble.xcodeproj -scheme Noble -destination 'platform=iOS Simulator,name=<um iPhone disponível>' build` (UI/lógica); device real para captura.
- Launch args úteis (ver `AppRouter`/`MainView`): `--start-main`, `--show-camera`, `--show-card-detail`, `--show-portfolio`, `--show-auction`, `--show-live`, `--tab-market`, `--tab-activity`, `--tab-profile`, e **`--mock-capture`** (roda o pipeline REAL S2–S4 com fotos mock do bundle — validação no Simulator sem câmera).
- Nota Dropbox: o repo vive em pasta sincronizada; arquivos podem estar cloud-only. Se uma leitura falhar via shell, os conteúdos estão íntegros no git (`git show HEAD:<path>`).

## Estado atual do código (12 jun 2026 — pós S1–S4)

- **S1–S4 implementadas por completo em código** (aguardando build/verificação em device físico + calibração no golden set):
  - Captura: detecção Vision ao vivo, quality gates reais, auto-shutter, fluxo frente+verso, **burst anti-glare ×3** (`captureBurst` → `GlareReducer`: retifica cada frame e compõe por mínimo via darken blend).
  - Processamento: `PerspectiveRectifier` (preserva aspecto detectado; fallback assistido por `SegmentationService` iOS 17+); `HolderClassifier` heurístico (label band + aspecto + retângulo interno) preseleciona o holder no picker — usuário sempre confirma.
  - Persistência: `CardEntity` (+ `CardFinish`) + `CardStore`, imagens em disco, MY SCANS no Profile.
  - Viewer (`Features/Viewer/`): three.js r160 UMD **inlined** (nunca ES module via file:// — CORS bloqueia no WKWebView); geometria por holder dimensionada pela textura; verso real; gyro tilt; **5 finish presets com iridescência PBR** (base/chrome/prizm/refractor/holo) — seletor FINISH no detail de scans reais, mocks mapeados por `CardArtStyle`.
- `CardDetailView` aceita `entity:` opcional — esconde dados mock e segue D4 (sem preço inventado). `Features/CardDetail/SplatViewerView.swift` e `splat-viewer.html` estão esvaziados (mount bloqueia delete) — não recriar.
- Após mudar arquivos: `xcodegen generate`; testes com ⌘U (target `NobleTests`).
- **S5 implementada**: `CardIdentificationService` (protocolo, D2) + `XimilarService` (`sport_id`, cache SHA-256 em disco — re-scan não gasta créditos, sem retry automático em cota) + `IdentifyCardView` (sheet de candidatos; gasto de crédito é sempre 1 tap explícito; entrada manual). Key real em `Config/Secrets.xcconfig` (**gitignored — nunca commitar**; fresh clone: copiar de `Secrets.example.xcconfig`); injetada via Info.plist `XimilarAPIKey`. Resposta crua fica em `CardEntity.identificationRawJSON` — S6 reaproveita `price_stats` sem nova chamada (parâmetro da API chama-se `price_stats`, não `pricing`). 1ª chamada em device: conferir shape no logger `ximilar` (parser tem fixture em `NobleTests/Fixtures/`).
- Próximo: S6 (preço transparente + PSA cert — conta PSA pendente). Thresholds de `CaptureQualityGate`/`HolderClassifier` centralizados no topo das classes para calibração em device.
