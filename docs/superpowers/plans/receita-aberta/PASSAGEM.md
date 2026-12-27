# Receita aberta: passagem para quem continua

Escrito em 26/12/2026. Leia isto primeiro; depois o desenho, o plano e o registro de andamento.

## O objetivo do dono do produto

O algoritmo do feed é aberto: um JSON que o leitor importa, exporta e edita à mão ou com qualquer IA. O pedido termina
**com a implementação completa em um novo build no TestFlight**.
Decisões dele, que não se reabrem:

- A receita tem só os parâmetros do feed. Nunca histórico, justificativa, nem marca de "aprendido" ou "escolhido à mão".
- O schema é muito detalhado, para uma IA entender em profundidade.
- Trabalhar na branch `feat/1.0.1`, sem cópia separada. O iPhone 14 Plus está à disposição.
- Falar com ele em português simples, sem jargão.

## Onde está cada coisa

| O quê | Onde |
|---|---|
| Desenho | `docs/superpowers/specs/2026-12-25-receita-aberta-design.md` |
| Plano, 13 tarefas | `docs/superpowers/plans/2026-12-25-receita-aberta.md` |
| Registro: decisões, pendências, commits | `.superpowers/sdd/2026-12-25-receita-aberta/progress.md` (só neste Mac, fora do git) |
| Regras de trabalho, pedidos e relatórios por tarefa | mesma pasta: `rules.md`, `task-N-brief.md`, `task-N-report.md` |
| Schema e regras de sentido | `feedmine/Resources/recipe-1.schema.json`, **gerado** por `scripts/recipe_schema.py` |
| Projeto que automatiza o iPhone | `.build/receita-aberta/phonecheck` (fora do git) |

Onde plano e registro divergem, vale o registro ("Ruling").

## Estado

| Tarefa | Estado |
|---|---|
| 1 a 9, 12a (misturar, no pacote), 11a (ler texto colado e escrever o pedido à IA) | prontas e revisadas |
| 10, o feed corre pela receita | código em `64f38fe1`, **sem revisão e sem medição** |
| 11, telas de receber, prévia e edição do JSON | não começou |
| 12b, telas "Criar com IA" e "Misturar" | não começou |
| 13, jornada, traduções, medições | não começou |
| Revisão geral, testes de lançamento, TestFlight | não começou |

Últimos testes: app 866, sem falha inesperada, mas uma falha está marcada como esperada (abaixo). Pacote 799, sem falha, em
`7efed645`. A bateria de lançamento e as jornadas não rodaram com este código.

## Decidido em 26/12/2026: manter a mistura

Ao converter um feed "Comida, inglês", o tema passou de 50,8% (motor antigo) para 100% dos cards. O dono do produto decidiu
**manter a mistura**: o feed convertido fica perto dos 51% de Comida que tinha. O limite de 25 pontos continua valendo para os três feeds;
hoje Tecnologia (13,5) e Cultura e Natureza (12,5) já estão dentro.

- Corrigir e tirar o `XCTExpectFailure` de `testAConvertedFeedStillLeansTheSameWay`. Não mudar o limite.
- Causa provável, a confirmar: a fila pergunta primeiro às fontes de maior preferência, e nada mais entra até o tema acabar.
- A solução não pode contrariar o schema: `prefer` nunca exclui nada nem muda a parte de uma faixa, e o arquivo não ganha marca de "convertido".
- Os cards da medição são simulados: conferir também com matérias reais.

## O que fazer, em ordem

1. **Terminar a 10.** Corrigir a mistura (acima). Seguir "What remains" em `task-10-report.md`: compilar com `INSTRUMENTATION` (o atalho `-recipe` nunca foi
   compilado), conferir 100 cards (cada faixa a até 5 pontos da parte pedida), medir compilação, composição e abertura no 14 Plus.
   Depois revisar tudo desde `7efed645`.
2. **11.** `RecipeInbox` e `RecipeRequest` já existem no pacote (`FeedDomain/Recipe`), não em `feedmine/Recipes` como diz o plano.
   API em `task-11a-report.md`. As mensagens do pacote são em inglês: traduzir na tela a partir de `kind`.
3. **12b.** Passar `breadth` = número de fontes de cada faixa **compilada sozinha**; sem isso uma faixa ampla engole as do outro feed.
4. **13.** Incluir `RecipeJourneyTests` na suíte `journeys` de `scripts/release_tests.py`. Textos novos a traduzir: listados nos
   relatórios 6, 11 e 12. O teste com três IAs reais é do dono do produto e não segura o TestFlight.
5. **Revisão geral**, com as pendências "minor (deferred)" do registro.
6. **TestFlight:**
   1. Tudo commitado; `scripts/release_tests.py run` (mínimos: pacote 550, app 700, jornadas 20). Depois disso só o número do build pode mudar.
   2. Subir `CFBundleVersion` em `feedmine/Info.plist` (hoje 74). Se a 1.0.1 já tiver sido aprovada, a versão também sobe.
   3. Commit, push, `scripts/release-testflight.sh`, que recusa árvore suja e cria a tag; enviar a tag.

## Limites

- O envio ao TestFlight está autorizado. **Só com o sim dele:** publicar o schema ou qualquer coisa no site, mexer em DNS, lançar na App
  Store. A 1.0.1 (74) está em revisão na Apple, com lançamento manual: não mexer.
- Chaves (`AuthKey_*.p8`, `private_keys/`) nunca entram no git.
- Nunca rodar `xcodegen` neste projeto. Arquivo novo do app entra à mão no `project.pbxproj` (4 entradas).
- Simulador só `FeedMine Bench`; aparelho só o iPhone 14 Plus. Os outros são de outros projetos ou de uso pessoal.
- Um `xcodebuild` por vez, com `-derivedDataPath .build/jump-dd` e `COMPILER_INDEX_STORE_ENABLE=NO`.
- `FeedDomain` importa só Foundation: `scripts/verify-runtime-v2-boundaries.sh`.

## Riscos conhecidos

- **Disco:** cerca de 1,6 GB livres. Medir antes de gerar o build. `git lfs prune` liberaria 1,3 GB, mas é cache dele: perguntar antes.
- **Duas falhas sem nome** em uma rodada do pacote, enquanto outro arquivo era editado; não voltaram. Se voltarem, anotar os nomes.
- `FeedComposerPreviewTests` falha quando roda sozinha e passa com a bateria inteira; parece anterior a este trabalho, não confirmado.
- Um feed de receita fica com a página pendente até a receita compilar: olhar a abertura fria no aparelho.
- Telas da tarefa 6 que ninguém viu: aviso antes de exportar, feed ilegível, cartão das faixas, aviso "Receita copiada", erro no backup.
