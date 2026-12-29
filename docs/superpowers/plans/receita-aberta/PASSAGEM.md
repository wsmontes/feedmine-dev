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

## Estado após os commits no GitHub em 26/12/2026

O repositório local estava em `bf23c495` quando a continuação foi enviada diretamente para `origin/feat/1.0.1`.
Antes de editar, confira a branch e as mudanças locais. Se a árvore estiver limpa e não houver divergência, atualize
com `git pull --ff-only origin feat/1.0.1`. Preserve o trabalho local se houver divergência. O registro fora do Git
ainda termina na passagem anterior. Não reaplique o arquivo `receita-10.patch`, já incluído em `ce59524c`.

| Tarefa | O que já está na branch |
|---|---|
| 1 a 9, 12a e 11a | Código e revisão da rodada anterior |
| 10 | `64f38fe1` e correção da fila em `ce59524c`. Saiu o `XCTExpectFailure`. O limite continua em 25 pontos. |
| 11 | `95f25f66` inclui arquivo, colagem, prévia local, seleção das fontes, editor e salvamento separado. |
| 12b | `86d097d4` inclui Criar com IA e Misturar. A largura de cada faixa vem da compilação isolada. |
| 13 | `6fa6861b` exige a jornada de 100 cards na bateria. `6d774ea1` inclui os 65 textos no catálogo. `8aa1d7e6` traz a simulação do High Quality. |

A verificação de tipos com módulos locais do Xcode incluiu `INSTRUMENTATION`, o trecho `-recipe`, as telas e os testes novos.
Passaram as verificações do schema (15), de idiomas (2), do script de lançamento (3) e das dependências do pacote.
Ainda faltam o build completo, a execução dos testes Swift e as medições em aparelho. Os números 866 e 799 da rodada anterior são históricos.

## Manter a mistura

O dono do produto decidiu manter Comida em inglês perto dos 50,8% do feed antigo. A fila esgotava as fontes preferidas
antes de consultar as demais. Agora intercala grupos, dando à busca 64% da força aplicada na composição da página.
As fontes dedicadas e pessoais mantêm prioridade. Não se alteram as partes das faixas nem se inclui a origem no arquivo.

Com o catálogo local e matérias simuladas, dez amostras de 100 cards deram 52% de Comida, 81–82% de Tecnologia e 93–98% de Cultura e Natureza.
Confirmar no teste Swift e com conteúdo real. A reserva do Bench tinha 221 matérias, nenhuma de Comida.
A [comparação do High Quality](HIGH-QUALITY.md) também é uma simulação.

## O que fazer, em ordem

1. **Terminar a 10.** Seguir as medições em `task-10-report.md`. Compilar Release com `INSTRUMENTATION` e conferir
   100 cards no FeedMine Bench. Cada faixa deve ficar a até 5 pontos da parte pedida, com oferta suficiente.
   Medir compilação, composição e abertura fria no iPhone 14 Plus. Cinco aberturas por cenário, conforme o plano.
2. **Conferir a 11.** Testar Arquivos, colagem, edição, modo offline, endereço recusado, importação duplicada, avisos e reabertura.
   Verificar a prévia nas faixas que combinam fontes inteiras e regras por matéria. Os títulos dos erros usam `kind`, os detalhes técnicos continuam em inglês.
3. **Conferir a 12b.** Percorrer os dois fluxos com VoiceOver e texto no máximo. Conferir a seleção de duas a cinco receitas e o retorno da IA.
4. **Concluir a 13.** Rodar a jornada, comparar os 300 cards reais e anotar as medições. O teste com três IAs reais é do dono do produto e não segura o TestFlight.
5. **Revisão geral** desde `7efed645`, incluindo as pendências menores do registro local.
6. **TestFlight**
   1. Confirmar o estado da 1.0.1 na Apple sem alterar a submissão. Se já aprovada, ajustar a versão antes dos testes.
   2. Com tudo commitado, rodar `scripts/release_tests.py run` com mínimos de 550 no pacote, 700 no app e 20 nas jornadas.
   3. Só depois subir `CFBundleVersion` em `feedmine/Info.plist` (hoje 74). Só o número do build pode mudar depois da bateria.
   4. Commit, push, `scripts/release-testflight.sh`, confirmar envio e enviar a tag criada.

## Limites

- O envio ao TestFlight está autorizado. **Só com o sim dele:** publicar o schema ou qualquer coisa no site, mexer em DNS, lançar na App
  Store. A 1.0.1 (74) está em revisão na Apple, com lançamento manual: não mexer.
- Chaves (`AuthKey_*.p8`, `private_keys/`) nunca entram no git.
- Nunca rodar `xcodegen` neste projeto. Arquivo novo do app entra à mão no `project.pbxproj` (4 entradas).
- Simulador só `FeedMine Bench`; aparelho só o iPhone 14 Plus. Os outros são de outros projetos ou de uso pessoal.
- Um `xcodebuild` por vez, com `-derivedDataPath .build/jump-dd` e `COMPILER_INDEX_STORE_ENABLE=NO`.
- `FeedDomain` importa só Foundation: `scripts/verify-runtime-v2-boundaries.sh`.

## Riscos conhecidos

- **Disco**. Restavam cerca de 155 MB. O dono autorizou `git lfs prune --verify-remote`. A autenticação local do GitHub falhou e a limpeza não foi feita. Só remover objetos confirmados no servidor. Medir o espaço antes do build.
- **Duas falhas sem nome** em uma rodada do pacote, enquanto outro arquivo era editado; não voltaram. Se voltarem, anotar os nomes.
- `FeedComposerPreviewTests` falha quando roda sozinha e passa com a bateria inteira; parece anterior a este trabalho, não confirmado.
- Um feed de receita fica com a página pendente até a receita compilar: olhar a abertura fria no aparelho.
- Telas da tarefa 6 que ninguém viu: aviso antes de exportar, feed ilegível, cartão das faixas, aviso "Receita copiada", erro no backup.
