# Noble — Estudo de Monetização: Camada SaaS + Marketplace

*Registro da discussão de 12 jun 2026 · status: estudo/possibilidade, sem decisão tomada · companion de `scanner-3d-analise-e-roadmap.md`*

---

## 1. Contexto e pergunta estudada

**Plano original:** criar comunidade → gerar valor no app → construir base de usuários → lançar marketplace como monetização.

**Pergunta do estudo:** faz sentido adicionar um modelo SaaS (assinatura) para aumentar margem/receita? O objetivo não é ter assinantes no dia 1, mas poder afirmar que *o app é monetizável desde o dia 1* — que não é apenas centro de custo enquanto a rede cresce.

## 2. Tese (conclusão do estudo)

Os dois planos não competem — **a camada SaaS financia o plano da comunidade**. O caminho comunidade → marketplace tem um vale de 1–2 anos em que o app só queima dinheiro, e no Noble a queima cresce com o sucesso: cada scan tem custo de API (identificação/preço). Sem camada de receita, crescimento viral = crescimento de passivo.

A assinatura resolve as duas pontas simultaneamente:

1. **Margem** nos usuários que pagam.
2. **Disjuntor de custo** nos que não pagam — o cap do free tier limita o custo variável por usuário. Este é o argumento mais forte do "monetizável dia 1": não é receita cedo, é nunca ter unit economics negativos sem teto.

**Precedente direto:** o CollX opera exatamente essa sequência — scan grátis → assinatura Pro/Gold → comissão de marketplace como segunda curva. Modelo em camadas é o padrão da categoria, não aposta exótica.

**Frase-síntese (pitch/posicionamento):**
> "Freemium com margem SaaS habilitada desde o dia 1; marketplace como segunda curva de receita quando a rede tiver liquidez."

## 3. Por que SaaS se sustenta no Noble especificamente

1. **Valor single-player:** a coleção em 3D vale sem rede social — paywall cedo não mata o produto como mataria um marketplace dependente de liquidez.
2. **Custo marginal real por usuário** (APIs): free ilimitado é passivo de custo, não generosidade.
3. **Marca premium:** "Noble" e todo o design comunicam luxo; cobrar barato desmentiria o posicionamento.
4. **Psicologia do público:** colecionador gasta em hobby por **identidade**, não utilidade — raro caso de disposição a pagar alta em consumer.

## 4. A regra de ouro (protege o plano original)

**O paywall nunca toca no que cria a comunidade.** Postar, seguir, ver coleções, compartilhar — grátis, sempre, porque é o que gera o efeito de rede que o marketplace precisará. O paywall fica no **valor privado**: capacidade, customização, qualidade de export, profundidade de dados. Quem não paga ainda alimenta a rede; quem paga financia a operação.

Corolário: **não cobrar pelo que concorrentes dão de graça.** Scan + identificação + preço básico viraram commodity (TCGplayer e eBay: grátis e ilimitado). Cobrar pelo que só o Noble tem: o showcase 3D.

## 5. Esboço de tiers (rascunho, não decidido)

| | Free | Noble+ (~US$ 7–10/mês) |
|---|---|---|
| Scans | Ilimitados | Ilimitados |
| Coleção em 3D | Cap de ~25–50 cards | Ilimitada |
| Export social | Com marca d'água | 4K limpo |
| Foil/cenas | Básico | Premium |
| Dados de mercado | Preço atual | Comps transparentes + histórico |
| Cert lookup (PSA) | Limitado | Ilimitado |

Mecânica do cap de coleção é comprovada na categoria: CollX corta em 500 itens, Ludex em ~60. Marca d'água no export é growth loop (cada share = aquisição) e sua remoção é upsell clássico.

**Benchmark de preços da categoria (jun 2026):** CollX Pro $9,99/mês ou $99,99/ano · CollX Gold $24,99/mês · Ludex $3,99–24,99/mês · Collectr PRO freemium · TCGplayer/eBay/PSA/Rare Candy grátis (monetizam por marketplace próprio).

## 6. O que "dia 1" significa na prática

- Paywall ativo no lançamento = **instrumento de descoberta de preço e sinal de demanda**, não receita relevante (base zero de usuários ⇒ aprender em 2–3 semanas se alguém paga e quanto).
- Considerar **oferta founder** no lançamento (anual com desconto ou lifetime limitado): converte comunidade inicial, gera caixa antecipado e ancora valor.
- Implementação mínima — **uma semana, não um sistema de billing**: StoreKit 2, uma assinatura, 2–3 entitlements (cap de coleção, marca d'água, foils premium). Apple Small Business Program: comissão de 15% até US$ 1M/ano.
- ⚠️ Risco de processo identificado: "cogitar SaaS" virar desculpa para adiar o que precisa estar impecável — a captura/scanner. Monetização não entra no caminho crítico das Fases 1–2 do roadmap.

## 7. Oportunidade futura: o SaaS "de verdade" é B2B

O colecionador é freemium consumer; o **vendedor** é SaaS com alta disposição a pagar. Sellers de eBay/Whatnot e lojas pagariam múltiplos da assinatura consumer por listings com o render 3D do Noble — foto é o fator nº 1 de conversão em venda de cards. Guardar como segunda fase (depois do core pronto): "Noble for Sellers" — pipeline de captura 3D como ferramenta de trabalho.

## 8. Riscos e contrapontos registrados

1. **Fadiga de segunda assinatura:** muito colecionador já paga CollX ou Collectr. A tese precisa ser "outra categoria (identidade/showcase)", não "um price checker melhor". Se o usuário comparar feature a feature com CollX, a venda está perdida.
2. **Paywall mal posicionado mata a rede:** ver regra de ouro (§4).
3. **Preço Brasil:** se o lançamento incluir BR, localização de preço (R$) muda materialmente a margem — não decidido.
4. **Dependência da App Store:** 15–30% de comissão embutida em qualquer projeção.

## 9. Decisões em aberto (retomar daqui)

1. **Motivação do "dia 1":** runway/bootstrap (paywall mais agressivo) vs. validação de demanda (paywall mais leve + founder offer)? — *pergunta feita, sem resposta ainda.*
2. Preço exato e se haverá tier anual desde o início.
3. Cap do free tier (25? 50? — testar contra custo real de API por usuário).
4. Mercado de lançamento (US sports vs. Pokémon/TCG global+BR) — afeta preço, idioma e custo de APIs (ver doc do scanner, §8).
5. Quando introduzir "Noble for Sellers" no roadmap.
6. Se for pitch para investidor: montar a narrativa numérica do modelo em camadas (CAC↓ via export viral, ARPU assinatura, take-rate futuro).

## 10. Explicitamente deixado de lado (por ora)

- Monetizar via ads — incompatível com posicionamento premium.
- One-time purchase em vez de assinatura — não cobre custo recorrente de API nem financia o vale até o marketplace.
- Marketplace antecipado — continua sendo fase 2, depende de liquidez da rede.
- AI grading pago — risco de reputação (ver doc do scanner, §5.5).

## Referências

Dados de pricing e modelo dos concorrentes: pesquisa de 12 jun 2026 registrada em `scanner-3d-analise-e-roadmap.md` (Apêndices A e B) — fontes primárias: collx.app/collx-pro · collx.app/collx-gold · ludex.com/membership · getcollectr.com/pro · pages.ebay.com/price-guide. Custos de API do scanner (unit economics do free tier): mesmo doc, §5–6.
