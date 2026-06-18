# DESIGN.md — Noble Innovations Design System

> Especificação canônica do design system do app Noble (SwiftUI, iOS 26, Liquid Glass).
> Fonte da verdade: `NobleApp/DesignSystem/` (tokens + componentes Swift). Este documento
> é o espelho legível e **portável** desse código — pensado para ser reaproveitado em outros
> sistemas (web, Android, Figma via Tokens Studio, etc.).
>
> **Regra de ouro:** o código Swift vence em caso de divergência. Ao mudar um token ou
> componente lá, atualize este arquivo.
>
> Convenção: prosa em PT-BR; **todos os nomes de token, valores e código em inglês (US)**.

---

## 1. Princípios

O Noble é um app para colecionadores de *sports cards* que transforma o card físico em
asset 3D interativo. A linguagem visual é **editorial, agressiva e premium** — pensada para
parecer uma revista esportiva impressa de luxo, não um app genérico.

1. **Dark-first.** A base é preta (`nobleBlack`). Cor e luz são usadas com intenção, nunca
   como wallpaper. Superfícies sobem em luminância por camadas (`black → surface → elevated`).
2. **Tipografia como imagem.** Títulos em *display condensado* (Anton/"Druk") em caixa alta,
   tracking negativo, ocupando a tela. O texto é o herói visual.
3. **Laranja é ação e marca.** `nobleOrange` marca o que importa (CTA, foco, scan). Usado com
   parcimônia para manter impacto.
4. **Cantos retos para UI, cápsulas para status.** Botões e cards usam raios pequenos
   (`sharp`/`card`); badges e chips de status usam cápsula total (`pill`).
5. **Movimento físico.** Toda interação tem resposta tátil (haptics) + micro-animação com mola
   (spring). Brilhos/scan reforçam a fantasia "card foil / scanner".
6. **Transparência de dado (D4).** Quando exibir preço/valor, sempre com fonte e data; nunca
   inventar número. Componentes de stat suportam isso, mas a regra é de produto.

---

## 2. Fundamentos (Tokens)

### 2.1 Cor

Fonte: `Tokens/Colors.swift`. Espaço de cor sRGB. Hex em RGB de 24 bits.

| Token             | Hex       | RGB             | Uso |
|-------------------|-----------|-----------------|-----|
| **Marca** |
| `nobleOrange`     | `#FF4F1F` | 255, 79, 31     | Cor primária de marca/ação: CTAs, foco, scan line, links de destaque. |
| `nobleYellow`     | `#FFB800` | 255, 184, 0     | Acento secundário: rookie/RC, "for sale", shimmer, badges de destaque. |
| **Superfícies** |
| `nobleBlack`      | `#0A0A0A` | 10, 10, 10      | Fundo base do app (não é preto puro). |
| `nobleSurface`    | `#141414` | 20, 20, 20      | Cards, sheets, painéis sobre o fundo. |
| `nobleElevated`   | `#1F1F1F` | 31, 31, 31      | Elementos elevados (rows, controles sobre surface). |
| `nobleBorder`     | `#2A2A2A` | 42, 42, 42      | Bordas/divisores sutis (1–1.5 px). |
| **Texto** |
| `nobleTextPrimary`| `#FFFFFF` | 255, 255, 255   | Texto principal (`Color.white`). |
| `nobleMuted`      | `#888888` | 136, 136, 136   | Texto secundário, labels de eyebrow apagadas, captions. |
| **Semânticas** |
| `nobleSuccess`    | `#00D26A` | 0, 210, 106     | Alta de preço, gates aprovados, status positivo. |
| `nobleLive`       | `#FF1744` | 255, 23, 68     | Estado "LIVE" / urgência / baixa de preço. |
| `nobleVerified`   | `#0095F6` | 0, 149, 246     | Selo verificado (azul tipo IG). |

**Gradiente de avatar** (identidade visual de usuário, `Components/Avatar.swift`) — angular:
`#FF4F1F → #FFB800 → #00D26A → #0066FF → #FF4F1F`.

**Helper de cor (Swift):**
```swift
Color(hex: 0xFF4F1F)              // opaco
Color(hex: 0x0A0A0A, alpha: 0.5) // com opacidade
```

**Opacidades recorrentes** (não são tokens, mas padrões consistentes):
`0.85`/`0.7` para texto branco rebaixado, `0.55` para sombras de card, `0.12`–`0.18` para
overlays de halftone/foil, `0.4`/`0.15` para gradientes de borda.

### 2.2 Tipografia

Fonte: `Tokens/Typography.swift`. Fontes registradas em `Info.plist`/`project.yml`
(`UIAppFonts`) e empacotadas em `NobleApp/Resources/Fonts/`.

| Família (API)        | Arquivo                 | PostScript / nome     | Papel |
|----------------------|-------------------------|-----------------------|-------|
| `Font.druk(_:)`      | `Anton-Regular.ttf`     | `Anton-Regular`       | **Display** condensado, caixa alta. O herói visual. |
| `Font.inter(_:weight:)` | `Inter-Variable.ttf` | `Inter`               | UI/corpo/labels. Pesos: `regular, medium, bold, black`. |
| `Font.caveat(_:)`    | `Caveat-Variable.ttf`   | `Caveat` (bold)       | Acento manuscrito/script. |
| `Font.mono(_:)`      | `JetBrainsMono-Bold.ttf`| `JetBrainsMono-Bold`  | Números/código/contadores. |

> Nota: a API expõe `druk` como apelido histórico — a fonte real bundlada é **Anton**
> (substituto open-source de Druk Wide/Condensed). Mantido o nome `druk` por compatibilidade.

**Pesos do Inter** (`InterWeight`): `.regular → .regular`, `.medium → .medium`,
`.bold → .bold`, `.black → .black`.

**APIs:**
```swift
Font.druk(64)                       // Anton 64pt
Font.inter(16, weight: .black)      // Inter Black 16pt
Font.caveat(36)                     // Caveat Bold 36pt
Font.mono(11)                       // JetBrains Mono Bold 11pt
```

#### Escala de estilos de texto (text styles)

Derivada dos componentes. Tamanhos em pt; tracking em pt (SwiftUI `.tracking`).

| Estilo        | Fonte           | Tamanho (default / range) | Tracking | Caixa | Cor default     | Origem |
|---------------|-----------------|---------------------------|----------|-------|-----------------|--------|
| Display / Hero| Anton           | 64 (20–96)                | −1       | como veio | `white`     | `DisplayText` |
| Stat value    | Anton           | 26                        | 0        | como veio | `white`     | `StatBlock` |
| Eyebrow       | Inter Bold      | 11 (9–11)                 | +2       | UPPER | `nobleOrange`   | `EyebrowText` |
| Button label  | Inter Black     | 16                        | +0.5     | UPPER | depende do style| `NobleButton` |
| Pill label    | Inter Black     | 11 (9–11)                 | +1.5     | UPPER | depende do style| `NoblePill` |
| Script accent | Caveat Bold     | 36 (36–56)                | 0        | como veio | `nobleOrange` | `ScriptText` |
| Countdown     | System Mono Heavy | 11                      | 0        | —     | `white`         | `CountdownChip` |

Display usa `lineLimit(1)`, `minimumScaleFactor(0.5)` e `tracking(-1)` — encolhe antes de
quebrar. Eyebrow/Button/Pill são sempre `.uppercase`.

### 2.3 Espaçamento

Fonte: `Tokens/Spacing.swift`. Escala base-4 com saltos editoriais grandes no topo.

| Token   | Valor | Uso típico |
|---------|-------|-----------|
| `xs`    | 4     | gaps mínimos, padding vertical de pill |
| `s`     | 8     | padding horizontal de pill, gaps internos |
| `m`     | 12    | gap médio entre itens |
| `l`     | 16    | padding vertical de botão, padding padrão de conteúdo |
| `xl`    | 24    | padding horizontal de botão, margem de seção |
| `xxl`   | 32    | separação entre blocos |
| `xxxl`  | 48    | respiro grande |
| `hero`  | 64    | margens de hero |
| `mega`  | 96    | espaço dramático full-bleed |

### 2.4 Raio de canto

Fonte: `Tokens/Radius.swift`.

| Token   | Valor  | Uso |
|---------|--------|-----|
| `sharp` | 4      | botões, chips retos — assinatura "editorial". |
| `card`  | 12     | cards, painéis, sheets pequenas. |
| `sheet` | 20     | bottom sheets / modais grandes. |
| `pill`  | 9999   | cápsula total — badges, pills, avatares (via `Capsule()`). |

> Cards de imagem usam raios "continuous" próprios (6 para asset real, 10 para procedural) —
> ver §3.11. UI estrutural usa os tokens acima.

### 2.5 Elevação / Sombra

Não há token nomeado; o padrão de sombra é consistente:

| Contexto              | Cor            | Radius | Offset (x, y) |
|-----------------------|----------------|--------|---------------|
| Card de imagem (asset)| `black` @ 0.55 | 14     | (0, 6) |
| Card procedural       | `black` @ 0.55 | 16     | (0, 8) |
| Glow de scan line     | `nobleOrange` @ 0.9 | 8 | (0, 0) |

Elevação por cor de superfície (`black → surface → elevated`) é o mecanismo primário de
profundidade; sombra é reservada a objetos "físicos" (cards).

---

## 3. Componentes

Todos em `NobleApp/DesignSystem/Components/`. Para cada um: propósito, variantes, specs e
parâmetros públicos.

### 3.1 DisplayText
Título display condensado — o elemento tipográfico herói.
- **Parâmetros:** `text`, `size = 64`, `color = .white`, `lineHeight?`.
- **Specs:** Anton; `tracking(-1)`; `lineLimit(1)`; `minimumScaleFactor(0.5)`;
  `fixedSize(vertical)`.
- **Uso:** empilhar com `spacing` negativo (ex.: `-18`) para herói multi-linha colado.
```swift
VStack(alignment: .leading, spacing: -18) {
    DisplayText("YOUR", size: 96, color: .nobleBlack)
    DisplayText("COLLECTION", size: 96, color: .nobleBlack)
}
```

### 3.2 EyebrowText
Label sobrescrito (kicker) acima de títulos / metadados.
- **Parâmetros:** `text`, `color = .nobleOrange`, `size = 11`.
- **Specs:** Inter Bold; `tracking(2)`; `.uppercase`.
- **Variações de cor por contexto:** `nobleOrange` (default), `nobleBlack` (sobre fundo claro/
  laranja), `nobleLive` ("LIVE NOW"), `nobleMuted` (labels de stat, size 9).

### 3.3 ScriptText
Acento manuscrito para dar calor humano em meio ao display agressivo.
- **Parâmetros:** `text`, `size = 36`, `color = .nobleOrange`, `rotation = -2`.
- **Specs:** Caveat Bold; `rotationEffect` em graus.
- **Uso:** sobrepor a títulos display (ex.: "Buzz", "rendering").

### 3.4 NobleButton
Botão de ação primário com haptics e estado de pressão.
- **Parâmetros:** `title`, `style = .primaryOrange`, `fullWidth = false`, `action`.
- **Estilos:**
  | Style              | Fundo         | Texto       | Borda |
  |--------------------|---------------|-------------|-------|
  | `.primaryOrange`   | `nobleOrange` | `nobleBlack`| — |
  | `.primaryBlack`    | `nobleBlack`  | `white`     | — |
  | `.secondaryOutlined`| `clear`      | `nobleOrange`| `nobleOrange` 2px |
- **Specs:** label Inter Black 16, `tracking(0.5)`, `.uppercase`; padding `vertical: l (16)`,
  `horizontal: xl (24)`; raio `sharp (4)`.
- **Haptic:** `UIImpactFeedbackGenerator(style: .medium)` no toque.
- **Pressão (`NoblePressedStyle`):** `scaleEffect 0.97`, `opacity 0.88`,
  `spring(response: 0.25, dampingFraction: 0.7)`.

### 3.5 NoblePill
Badge/chip de status em cápsula.
- **Parâmetros:** `text`, `style = .filledOrange`, `size = 11`.
- **Estilos:**
  | Style          | Fundo         | Texto       | Borda |
  |----------------|---------------|-------------|-------|
  | `.filledOrange`| `nobleOrange` | `nobleBlack`| — |
  | `.filledYellow`| `nobleYellow` | `nobleBlack`| — |
  | `.filledGreen` | `nobleSuccess`| `nobleBlack`| — |
  | `.filledLive`  | `nobleLive`   | `white`     | — |
  | `.outlined`    | `clear`       | `white`     | `white` 1px |
- **Specs:** Inter Black; `tracking(1.5)`; `.uppercase`; padding `horizontal: s (8)`,
  `vertical: 4`; `Capsule()`.

### 3.6 Avatar
Avatar de usuário com gradiente angular de marca (placeholder identitário).
- **Parâmetros:** `size = 28`, `hue = 0` (gira o gradiente), `ring? = nil`.
- **Specs:** `Circle` com `AngularGradient` (cores em §2.1); ring opcional 2px.

### 3.7 CountdownChip
Contador regressivo (leilões/drops) com pulso.
- **Parâmetros:** `initialMs`, `urgent = false`.
- **Specs:** texto System Mono Heavy 11, `monospacedDigit`; formato `H:MM:SS` ou `M:SS`;
  cápsula `nobleBlack` (normal) / `nobleLive` (urgente); borda `nobleBorder`/`nobleLive` 1.5px;
  dot pulsante 7px (`nobleSuccess`/`white`), pulse `easeInOut 0.6` repeatForever.

### 3.8 StatBlock
Linha de estatísticas com divisores laranja verticais.
- **Tipo:** `StatItem(_ label, _ value, color: .white)`; `StatBlock(items:)`.
- **Specs:** label = `EyebrowText(color: .nobleMuted, size: 9)`; value = Anton 26; divisor
  `Rectangle` `nobleOrange` 1×56px entre colunas.
- **Convenção semântica:** usar `nobleSuccess`/`nobleLive` no `color` do value para deltas
  (ex.: "▲ 12.4%").

### 3.9 Sparkline
Mini-gráfico de tendência de preço.
- **Parâmetros:** `width`, `height`, `isUp`, `filled = false`.
- **Specs:** cor `nobleSuccess` (up) / `nobleLive` (down); linha `lineCap/Join: round`,
  largura 1.6 (linha) / 2.5 (filled); área preenchida com `color.opacity(0.12)`.

### 3.10 AsteriskMark
Marca gráfica de marca (estrela de 8 pontas) — selo/ornamento.
- **Parâmetros:** `size = 24`, `color = .nobleOrange`.
- **Specs:** `AsteriskShape` (8 pontas, `innerRadius = outer * 0.32`). Reutilizável como
  bullet, selo, ou textura em escala grande.

### 3.11 SportsCardView
Render procedural de sports card (conteúdo mock; coleção real usa imagem em disco).
- **Parâmetro:** `card: CardMock`.
- **Comportamento:** se há `imageAssetName` válido → `Image` com raio 6 + sombra; senão →
  card procedural em 6 camadas, aspect `5:7`, raio 10 + sombra.
- **Camadas:** (1) background por estilo, (2) refractor/holo overlay (`.plusLighter`),
  (3) figura do esporte (SF Symbol), (4) foil shine de topo, (5) conteúdo (marca/nome/badges),
  (6) borda por estilo.
- **Estilos de card** (`CardArtStyle`): `vintage`, `chrome`, `prizm`, `optic`, `pokemonHolo`,
  default moderno. Estes mapeiam para os *finish presets* do viewer 3D (base/chrome/prizm/
  refractor/holo) — ver CLAUDE.md.
- **Símbolos por esporte:** NBA `figure.basketball`, NFL `figure.american.football`,
  MLB `figure.baseball`, NHL `figure.hockey`, default `sparkles`.

> Este componente é específico de domínio. Para reuso fora do Noble, leve **a técnica de
> camadas/foil**, não o conteúdo de card.

### 3.12 HalftonePattern
Overlay de pontos halftone (textura editorial impressa).
- **Parâmetros:** `dotSize = 2`, `spacing = 12`, `color = .nobleBlack`.
- **Specs:** `Canvas` desenhando grid de elipses; `allowsHitTesting(false)`.
- **Uso:** sobre laranja com `nobleBlack.opacity(0.12)`; sobre preto com
  `nobleOrange.opacity(0.15)`.

---

## 4. Movimento e Modificadores

Em `NobleApp/DesignSystem/Modifiers/`. O sistema de movimento favorece **springs** e loops
contínuos com `.plusLighter` + `.clipped()`.

### 4.1 ShimmerEffect (`.modifier(ShimmerEffect())`)
Brilho diagonal que varre o elemento (destaque "premium"/novo).
- Faixa `nobleYellow.opacity(0.55)` rotacionada −22°, 60% da largura; `linear 1.6s`
  repeatForever; `blendMode(.plusLighter)`; `clipped()`.

### 4.2 ScanLineEffect (`.modifier(ScanLineEffect())`)
Barra de luz vertical estilo scanner (fantasia de captura).
- Halo `nobleOrange.opacity(0.28)` (42% da altura) + core line 2.5px
  `nobleOrange→nobleYellow→nobleOrange` com glow; `linear 1.6s` top→bottom repeatForever;
  `.plusLighter`. **Aplicar depois do `clipShape` do conteúdo.**

### 4.3 EngagementBurst (`.engagementBurst(_:trigger:)`)
Micro-celebração para like/comment/share/bookmark.
- Estilos: `.toggle` (scale +0.18, rotação 3D 22° eixo y/z) e `.tap` (scale +0.18, rotação
  18° eixo x). `phaseAnimator [0,1,0]`; spring "ataque" `response 0.16, damping 0.62`,
  "retorno" `response 0.30, damping 0.85`.

### 4.4 Padrões de mola (springs canônicos)
| Uso                  | response | dampingFraction |
|----------------------|----------|-----------------|
| Pressão de botão     | 0.25     | 0.70 |
| Burst — ataque       | 0.16     | 0.62 |
| Burst — retorno      | 0.30     | 0.85 |

### 4.5 Loops contínuos
| Efeito       | Curva       | Duração | Repetição |
|--------------|-------------|---------|-----------|
| Shimmer      | linear      | 1.6s    | forever, sem auto-reverse |
| Scan line    | linear      | 1.6s    | forever, sem auto-reverse |
| Countdown pulse | easeInOut| 0.6s    | forever, auto-reverse |

---

## 5. Iconografia

- **SF Symbols** é o set de ícones (sem ícones custom além de `AsteriskShape`).
- Renderização hierárquica (`symbolRenderingMode(.hierarchical)`) para figuras de card.
- Ações sociais usam pares preenchido/contorno (`flame`/`flame.fill`, `bookmark`/`bookmark.fill`).
- Tamanhos comuns de UI social: 28pt semibold.

---

## 6. Háptica

A háptica é parte do design system, não um detalhe.
- **Toque de botão:** `UIImpactFeedbackGenerator(style: .medium)` (em `NobleButton`).
- Convenção: toda ação primária e todo toggle social devem ter feedback tátil + `EngagementBurst`.

---

## 7. Tokens portáveis (para outros sistemas)

Tabela de tokens neutra de plataforma + export pronto para CSS. Use como base para Tokens
Studio (Figma), Style Dictionary, Tailwind theme, Android resources, etc.

### 7.1 CSS Custom Properties
```css
:root {
  /* Brand */
  --noble-orange: #FF4F1F;
  --noble-yellow: #FFB800;

  /* Surfaces */
  --noble-black:    #0A0A0A;
  --noble-surface:  #141414;
  --noble-elevated: #1F1F1F;
  --noble-border:   #2A2A2A;

  /* Text */
  --noble-text-primary: #FFFFFF;
  --noble-muted:        #888888;

  /* Semantic */
  --noble-success:  #00D26A;
  --noble-live:     #FF1744;
  --noble-verified: #0095F6;

  /* Typography families */
  --noble-font-display: "Anton", sans-serif;        /* "Druk" */
  --noble-font-body:    "Inter", sans-serif;
  --noble-font-script:  "Caveat", cursive;
  --noble-font-mono:    "JetBrains Mono", monospace;

  /* Type tracking (letter-spacing) — px equivalents */
  --noble-track-display: -1px;
  --noble-track-eyebrow:  2px;
  --noble-track-button:   0.5px;
  --noble-track-pill:     1.5px;

  /* Spacing scale */
  --noble-space-xs:   4px;
  --noble-space-s:    8px;
  --noble-space-m:   12px;
  --noble-space-l:   16px;
  --noble-space-xl:  24px;
  --noble-space-xxl: 32px;
  --noble-space-xxxl:48px;
  --noble-space-hero:64px;
  --noble-space-mega:96px;

  /* Radius scale */
  --noble-radius-sharp: 4px;
  --noble-radius-card: 12px;
  --noble-radius-sheet:20px;
  --noble-radius-pill: 9999px;

  /* Elevation */
  --noble-shadow-card: 0 6px 14px rgba(0,0,0,0.55);
  --noble-shadow-card-lg: 0 8px 16px rgba(0,0,0,0.55);
}
```

### 7.2 Tokens em formato chave→valor (DTCG-friendly)
```
color.brand.orange        #FF4F1F
color.brand.yellow        #FFB800
color.surface.black       #0A0A0A
color.surface.base        #141414
color.surface.elevated    #1F1F1F
color.surface.border      #2A2A2A
color.text.primary        #FFFFFF
color.text.muted          #888888
color.semantic.success    #00D26A
color.semantic.live       #FF1744
color.semantic.verified   #0095F6

font.family.display       Anton
font.family.body          Inter
font.family.script        Caveat
font.family.mono          JetBrains Mono Bold

space.xs   4    space.s    8    space.m   12   space.l   16
space.xl   24   space.xxl  32   space.xxxl 48   space.hero 64   space.mega 96

radius.sharp 4   radius.card 12   radius.sheet 20   radius.pill 9999
```

---

## 8. Mapa de arquivos (fonte da verdade)

```
NobleApp/DesignSystem/
├── Tokens/
│   ├── Colors.swift        → §2.1
│   ├── Typography.swift    → §2.2
│   ├── Spacing.swift       → §2.3
│   └── Radius.swift        → §2.4
├── Components/
│   ├── DisplayText.swift   → §3.1     ├── StatBlock.swift     → §3.8
│   ├── EyebrowText.swift   → §3.2     ├── Sparkline.swift     → §3.9
│   ├── ScriptText.swift    → §3.3     ├── AsteriskMark.swift  → §3.10
│   ├── NobleButton.swift   → §3.4     ├── SportsCardView.swift→ §3.11
│   ├── NoblePill.swift     → §3.5     └── HalftonePattern.swift→ §3.12
│   ├── Avatar.swift        → §3.6
│   └── CountdownChip.swift → §3.7
└── Modifiers/
    ├── ShimmerEffect.swift     → §4.1
    ├── ScanLineEffect.swift    → §4.2
    └── EngagementBurst.swift   → §4.3

Fontes: NobleApp/Resources/Fonts/{Anton-Regular,Inter-Variable,Caveat-Variable,JetBrainsMono-Bold}
Registro: project.yml / NobleApp/Info.plist (UIAppFonts)
```

---

## 9. Notas de reuso

- **Fontes:** Anton, Inter, Caveat e JetBrains Mono são open-source (OFL/Apache). Podem ser
  reembarcadas em outros sistemas; baixe das fontes oficiais (Google Fonts / repositórios
  oficiais) para garantir licença.
- **Não é tema claro.** O sistema é dark-first; um tema claro exigiria redefinir superfícies e
  contrastes — não há tokens claros hoje.
- **Componentes de domínio** (`SportsCardView`) carregam regras de negócio do Noble; ao portar,
  extraia só os padrões visuais (camadas foil, halftone, sombra).
- **Háptica e blend modes** (`.plusLighter`) são específicos de Apple; em web/Android use o
  equivalente (`screen`/`lighten`; vibration API / `HapticFeedbackConstants`).
