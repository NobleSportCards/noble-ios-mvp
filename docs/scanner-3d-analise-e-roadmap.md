# Noble — Scanner 3D de Cards: Análise, Gaps e Roadmap

*Análise de produto + engenharia · 12 jun 2026 · baseada no código do repo e pesquisa de mercado/tecnologia*

---

## 1. Veredito executivo

O protótipo é teatro de UX de altíssima qualidade: o fluxo captura → processing → viewer 3D **parece** real, mas hoje a captura é uma única foto crua (o modo "VIDEO 3D" é um timer de 5s que tira 1 foto), o processing é uma barra de progresso fake de 3s, e o "3D" é uma caixa texturizada em Three.js dentro de um WKWebView — com o verso igual à frente e sempre dentro de um slab PSA, mesmo para card raw.

A descoberta mais importante da pesquisa muda a estratégia a seu favor: **scan 3D "de verdade" (fotogrametria / gaussian splatting) é o caminho errado para cards** — e ninguém sério faz assim. Objetos finos, planos e reflexivos quebram fotogrametria (a própria Apple documenta isso no Object Capture) e geram artefatos em splats. O padrão top-tier da indústria (Courtyard.io, NBA Top Shot, pokemoncards.io) é **"2.5D PBR"**: uma captura impecável da frente e do verso + render sintético premium com materiais físicos (foil, roughness, reflexos de ambiente). É mais barato, mais leve, roda a 60fps em qualquer iPhone — e fica visualmente *melhor* que um scan real.

Você já está, sem saber, a meio caminho do approach certo. O shader de acrílico no `splat-viewer.html` demonstra exatamente o conhecimento de PBR necessário. O que falta não é "fazer 3D" — é fazer a **captura** ser profissional e o render usar a captura de verdade.

**O espaço competitivo está aberto:** Courtyard exige enviar o card físico para um cofre nos EUA e espera 1–2 semanas pelo render 3D. Nenhum app de scanner (CollX, Ludex, TCGplayer, Collectr…) faz showcase 3D — todos são utilitários de preço com fotos 2D. Um "digital twin 3D self-serve em 30 segundos" não existe no mercado hoje.

---

## 2. Raio-X do código atual

| Componente | O que aparenta | O que realmente faz | Veredito |
|---|---|---|---|
| `CameraView` | Scan de vídeo 3D com checks de qualidade | Timer de 5s → 1 foto; pills "✓ LIGHTING ✓ FOCUS" são estáticas; crop central 5:7 sem detectar o card | Refazer o miolo, manter a UX |
| `CameraController` | — | Captura AVFoundation correta e limpa (foto única) | Boa base, expandir |
| `ProcessingView` | Pipeline de geração 3D (~30s) | Loop de 3s com progresso fake | Manter visual, ligar em pipeline real |
| `SplatViewerView` + `splat-viewer.html` | Gaussian splat do card | Three.js via **CDN** (quebra offline) renderizando box + slab acrílico procedural; verso = frente na captura; slab sempre presente | O HTML é o melhor asset do projeto; precisa de texturas reais e geometria condicional |
| Persistência | Coleção do usuário | Nenhuma — `CardMock` em memória, some ao fechar o app | Gap P0 |
| Identificação / preço | Valor de mercado, comps, pop report | Tudo mock; captura recebe valor fixo $1.200 | Fase 3 |
| `Models.swift` | — | `MarketData` já modela pop report, sales, trends — bom desenho antecipado | Manter |
| Design system / microinterações | — | Genuinamente excelente (haptics, scroll effects, Liquid Glass) | É o diferencial; preservar |

Detalhes que importam: o crop 5:7 está correto para cards (2,5"×3,5"), mas é um *center crop* — inclui fundo, dedos e perspectiva torta na textura "3D". O importmap do Three.js aponta para `unpkg.com`, então o viewer **quebra sem internet** e numa revisão da App Store com rede instável. O target iOS 26 está ok para protótipo; decide o piso real antes do TestFlight público.

---

## 3. Arquitetura alvo: o pipeline de captura profissional

O objetivo formulado em uma frase: **"da mão do usuário ao asset 3D lindo em menos de 60 segundos, com o card do jeito que ele estiver"** (raw, toploader, one-touch ou slab graded).

```
1. DETECÇÃO AO VIVO      VNDetectRectanglesRequest no preview (aspect ~0.715)
                         → moldura desenhada sobre o card real, não fixa
                         → quality gates REAIS: luz (histograma), foco, ângulo, distância
                         → auto-shutter quando estável (estilo scanner de documentos)

2. FRENTE + VERSO        fluxo de 2 capturas guiadas ("agora vire o card")
                         → detecção slab vs raw (proporção + label PSA no topo)

3. RETIFICAÇÃO           4 cantos detectados → CIPerspectiveCorrection
                         → card perfeitamente retangular, sem fundo torto

4. SEGMENTAÇÃO           VNGenerateForegroundInstanceMaskRequest (iOS 17+)
                         → remove fundo/dedos; recorte limpo do card ou slab

5. ANTI-GLARE            multi-frame estilo Google PhotoScan: 4–5 frames com o
   (crítico p/ acrílico) usuário guiado a mover levemente o phone; composição
                         por mínimo/mediana elimina reflexo do acrílico

6. MATERIAL FOIL (wow)   3 frames flash/tilt = photometric stereo simplificado
                         → foil mask + roughness map por pixel
                         → o holo/refractor brilha de verdade ao inclinar o phone

7. RENDER                texturas reais frente+verso → geometria condicional
                         (raw / toploader / one-touch / slab com label)
                         → tilt por giroscópio (CMMotionManager)

8. PERSISTÊNCIA          SwiftData local (imagens em arquivos, metadata no DB)
                         → coleção sobrevive ao restart; sync na v2
```

As etapas 1–4 usam só frameworks nativos da Apple (Vision/Core Image) — custo zero, on-device, offline. A etapa 5 é composição de imagens com Core Image. A etapa 6 tem prior art acadêmico sólido (Aittala et al. ECCV 2018: SVBRDF de uma foto com flash; pipelines flash/no-flash 2025) e pode começar simplificada: até um foil mask grosseiro já produz efeito premium.

### Decisão de render: Three.js vs RealityKit

| | Three.js no WKWebView (atual) | RealityKit nativo |
|---|---|---|
| Velocidade p/ protótipo | Já existe e está bom | Reescrever shader em MSL |
| Performance/bateria | WebGL2 ok; ~80–120MB RAM por webview | Melhor; integração SwiftUI direta |
| Giroscópio | Precisa de bridge JS | CMMotionManager direto |
| Futuro | Risco de review com webview pesada | SceneKit foi soft-deprecado na WWDC25; RealityKit é o caminho Apple; `ImagePresentationComponent` (iOS 26) gera cena espacial de foto |
| **Recomendação** | **Agora: manter, bundlando Three.js localmente** (sem CDN) e adicionando bridge de gyro | **v2: migrar** — o shader do HTML traduz quase 1:1 para `CustomMaterial` + MSL |

Regra de ouro de performance: o viewer 3D vive **só** na tela de detalhe (como hoje). No feed/grid, use snapshot estático ou o efeito CSS-like leve — nunca N webviews.

---

## 4. Gaps priorizados

**P0 — sem isso não é protótipo funcional** (é demo): detecção de retângulo + retificação de perspectiva; captura de frente E verso; verso real no render; Three.js bundlado offline; persistência SwiftData; quality gates reais no lugar das pills fake.

**P1 — o que torna profissional:** segmentação de fundo; anti-glare multi-frame para acrílico/slab; detecção automática raw vs slab com geometria correspondente; tilt por giroscópio; foil shader dirigido por mask; estados de erro (luz ruim, card cortado, blur) com retry elegante.

**P2 — o que torna competitivo:** identificação automática; valor de mercado; cert lookup PSA; customização visual; export social.

---

## 5. Funcionalidades acopladas ao scanner — análise

### 5.1 Identificação automática da carta ✅ fazer (Fase 3)

A stack viável para indie em 2026, em camadas:

| Camada | Ferramenta | Custo | Cobertura |
|---|---|---|---|
| API visual primária | **Ximilar** Collectibles (`tcg_id`/`sport_id`) | ~10–20 créditos/call; free tier 1.000 créditos/mês; planos desde ~€59/mês (confirmar na contratação) | 15+ TCGs + sports; retorna nome/set/número/paralelo e opcionalmente preços |
| Alternativa US-first | **CardSight AI** | Free tier 750 calls/mês; $14,95/mês (5k) | Baseball/football/basketball/hockey/Pokémon; claim do vendor: 99,5% <300ms; 11M+ catálogo |
| Fallback grátis on-device | Vision OCR (nome + número do card) → lookup em **Scryfall** (MTG), **pokemontcg.io**, **YGOPRODeck**, **TCGdex** (PT-BR!) | $0 | Só TCG; sports não tem DB aberto |
| Fallback raro | LLM vision (Gemini Flash ~$0,001/img) | Quase zero | Bom p/ leitura, ruim p/ paralelos/variantes |

Padrão de UX comprovado (CollX/TCGplayer): mostrar **2–3 candidatos** quando houver ambiguidade (paralelos/reprints) e deixar o usuário confirmar com um tap. Benchmarks de terceiros põem CollX em ~88% e Ludex ~89% de acerto no primeiro scan — errar faz parte; a diferença está em errar com elegância.

### 5.2 Valor de mercado ✅ fazer (Fase 3) — com os pés no chão

Realidade dura do mercado de dados: a **API do TCGplayer está fechada** para novos devs desde a aquisição pelo eBay, e **sold comps do eBay (Marketplace Insights) são partner-only**. O acessível hoje: **PriceCharting/SportsCardsPro** ($49/mês, API ilimitada, preços eBay-sourced raw + graded), os preços que já vêm na resposta do Ximilar/CardSight (listings ativos), e DBs grátis de TCG com preço (YGOPRODeck, Scryfall).

A oportunidade de produto: a reclamação nº 1 contra o CollX em reviews é **preço "caixa-preta" e impreciso** (caso citado: card avaliado a $5,75 vendendo por $174). Noble pode diferenciar com transparência — mostrar *de onde* veio o número ("últimas 10 vendas", com os comps visíveis) e um range em vez de um número falso-preciso. Seu `MarketData` já modela exatamente isso.

### 5.3 Cert lookup PSA 🎯 fazer — quase grátis, alto valor (Fase 3)

Se o pipeline detectou um slab, o OCR (Vision) lê o cert number de 8 dígitos no label → **API pública da PSA** (grátis, 100 calls/dia) → grade oficial + descrição + pop report. Identificação perfeita sem custo de API visual, e dados que enriquecem o showcase ("PSA 9 · pop 1.247"). Nenhum app faz OCR de cert ao vivo no viewfinder hoje — os concorrentes exigem QR ou digitação.

### 5.4 Personalização visual ✅ fazer — é o growth loop (Fase 4)

Baixo custo (o render já existe) e altíssimo alinhamento com o público "satisfação em ver a coleção": presets de foil/holo aplicáveis (estilo pokemon-cards-css, que faz holo premium só com blend modes + gyro), cenas/fundos de showcase, e — o mais importante — **export de vídeo/GIF do card girando** para Instagram/TikTok com marca d'água Noble discreta. Cada share é aquisição orgânica. Nenhum concorrente oferece isso.

### 5.5 O que NÃO fazer agora ❌

**AI grading** (estimar nota de condição): alto risco de reputação, os players que tentam (CardGrader.AI ~95% *claim* próprio) não são auditados, e o próprio CollX diz "we don't assess condition". **Marketplace/pagamentos**: outro produto inteiro, com regulatório. **Batch scanning**: otimização para dealers — seu público é o colecionador-showcase; volta depois. **Gaussian splatting real**: custo alto, resultado pior que 2.5D PBR para cards.

---

## 6. Roadmap proposto

| Fase | Escopo | Duração est. | Critério de aceite |
|---|---|---|---|
| **F1 — Captura verdadeira** | Rectangle detection ao vivo + auto-shutter, quality gates reais, frente+verso, retificação de perspectiva, SwiftData, Three.js bundlado | 2–3 sem | Capturar um card real e vê-lo no viewer com o verso real, em modo avião, sobrevivendo a restart |
| **F2 — Render premium** | Segmentação de fundo, anti-glare multi-frame, geometria raw/toploader/slab condicional, tilt por gyro, foil mask manual (toggle) | 2–3 sem | Card em one-touch acrílico capturado sob luz doméstica fica apresentável; raw card não aparece dentro de slab |
| **F3 — Inteligência** | Ximilar ou CardSight + confirmação de match (2–3 candidatos), PriceCharting, OCR de cert PSA, comps transparentes | ~2 sem | Scan de Pokémon/sports comum identifica certo >85% e mostra preço com fonte visível |
| **F4 — Showcase social** | Presets de foil, cenas, export vídeo/GIF, deep link de card | 1–2 sem | Vídeo do card girando compartilhado no Instagram em <3 taps |

**Custo de APIs**: protótipo/beta ≈ **$0/mês** (free tiers: Ximilar 1k créditos, CardSight 750 calls, PSA 100/dia, TCG DBs grátis). Lançamento ≈ **$50–110/mês** (PriceCharting $49 + plano de identificação conforme volume). Sem servidor próprio até precisar de sync.

---

## 7. Riscos e suposições a testar

**A suposição mais arriscada do produto** não é técnica: é que colecionadores querem *ver* a coleção em 3D, e não apenas *precificá-la* rápido (o job que CollX/Ludex já fazem com 20M+ cards de database). A aposta do Noble é no job emocional — orgulho, exibição, identidade — que os utilitários ignoram. Vale validar com 10–15 colecionadores antes da F3: mostre o viewer 3D com um card *deles* capturado na hora e observe se a reação é "uau, quero minha coleção assim" ou "ok, mas quanto vale?". O resultado define se identificação/preço é core ou apenas complemento.

Riscos técnicos, em ordem de preocupação: glare de acrílico sob luz doméstica ruim (mitigação: multi-frame + quality gates que recusam captura ruim com orientação clara); expectativa visual "Courtyard" com foto de celular (mitigação: o render sintético equaliza muito — fundo, luz e material são seus, só a textura vem do usuário); memória de WKWebView se o 3D vazar para feeds (mitigação: regra do snapshot); e dependência de vendor único para identificação (mitigação: camada de abstração + fallback OCR).

---

## 8. Decisões — ✅ RESOLVIDAS em 12 jun 2026 (ver `plano-de-desenvolvimento.md` §1)

1. **Render:** ✅ caminho recomendado — Three.js bundlado localmente agora; migração RealityKit na v2 (D1).
2. **Identificação:** ✅ Ximilar, via endpoint `sport_id`, atrás de abstração de serviço (D2).
3. **Público de lançamento:** ✅ apenas sports cards na v1 (D3).
4. **Posicionamento de preço:** ✅ transparência total — range + comps visíveis com fonte e data (D4).

*Este documento permanece como análise de referência; o plano de execução canônico é `plano-de-desenvolvimento.md`.*

---

## Apêndice A — Snapshot competitivo (jun 2026)

| App | Scan | 3D/Showcase | Preço dos dados | Modelo |
|---|---|---|---|---|
| CollX | Live CV, ~1–2s, 20M+ cards, ~88% | ❌ fotos 2D | eBay sold agregado, diário, caixa-preta | Free / Pro $9,99 / Gold $24,99 |
| Ludex | ~89% sports; Pokémon fraco | ❌ | eBay completed sales | Free limitado / $3,99–24,99 |
| TCGplayer | Claim 94%, todos TCGs, grátis | ❌ | Próprio marketplace, 15min | Grátis (marketplace) |
| Collectr | 20+ TCGs; sports "em breve" | ❌ | Histórico 2+ anos | Freemium |
| Rare Candy | Pokémon raw+graded | ❌ | — | Grátis |
| eBay app | Sports+TCG, grátis, US | ❌ | 2 anos de sold data 1P | Grátis |
| PSA app | Slabs (QR/cert) | ❌ (SecureScan = fotos 2D) | Pop report oficial | Grátis |
| Courtyard.io | ❌ (envia card físico, 1–2 sem) | ✅ render 3D profissional | Marketplace próprio | Custodial/NFT |
| **Noble (alvo)** | **Self-serve, frente+verso guiado** | **✅ 3D em ~60s no celular** | **Comps transparentes** | **A definir** |

## Apêndice B — Fontes principais

Mercado: collx.app/faq · collx.app/collx-pro · ludex.com/membership · help.tcgplayer.com (Scan FAQ) · slabfy.com/blog (comparativo mar/2026) · courtyard.io/about · psacard.com/publicapi/documentation. APIs: ximilar.com/pricing · docs.ximilar.com/collectibles/recognition · cardsight.ai/for-developers · pricecharting.com/api-documentation · scryfall.com/docs/api · docs.pokemontcg.io · ygoprodeck.com/api-guide · tcgdex.dev. Tecnologia: developer.apple.com (Object Capture limitations; VNDetectRectanglesRequest; VNGenerateForegroundInstanceMaskRequest; CustomMaterial; WWDC25 sessões 287/288) · github.com/simeydotme/pokemon-cards-css · github.com/scier/MetalSplatter · arxiv.org/abs/1804.05790 (SVBRDF com flash). Claims de accuracy de vendors (CardSight 99,5%; TCGplayer 94%; CardGrader 95%) não são auditados independentemente; benchmarks CollX ~88%/Ludex ~89% vêm de comparativos de terceiros.
