# Smart Feeds no FeedMine

**Revisão de 27 de dezembro de 2026** · `feedmine-dev` · `fix/1.0.1-build75` · `f0103fea` mais as alterações locais em oito arquivos. As referências de código abaixo apontam para essa versão local. O app chama o recurso de *Smart Bookmarks*.

## O que quebra a experiência

A busca encontra uma fonte, o leitor toca em “Seguir este termo” e o aplicativo passa a responder a outra pergunta. Dependendo dos controles marcados, o FeedMine pode trazer tudo o que aquela fonte publica, exigir uma menção literal em cada matéria ou deixar a fonte inteira fora da atualização. A tela não mostra qual dessas regras foi aplicada.

**O leitor deve poder prever o que vai receber antes de tocar em Seguir.** A prévia, a atualização e a ação de criar uma coleção precisam partir da mesma lista de fontes. Manteria separadas duas escolhas que já existem no produto, seguir um assunto e acompanhar tudo de certas fontes. Corrigiria primeiro os casos em que o app salva, coleta ou atualiza algo diferente do que o leitor selecionou.

Os 50 arquivos de teste foram preservados. Alterar palavras negativas em cada arquivo esconderia os problemas que eles ajudam a detectar.

## O que os testes demonstram

### A primeira divergência acontece depois da busca

Rodei as 50 consultas no catálogo embarcado de 77.125 fontes. Comparei os identificadores devolvidos pela busca local concluída com os que o Smart Feed seleciona antes dos filtros da tela. Houve **igualdade nos 50 casos**, com 588 pares de consulta e fonte, correspondentes a 577 fontes distintas. Esse resultado vale para esta amostra. A busca local impõe um limite de 200 fontes e as duas implementações usam campos diferentes.

Para cada par, criei uma publicação de controle intitulada “Bulletin 8821”, com resumo vazio. Repeti com o termo da consulta no título. Apliquei a função que decide se a publicação pertence ao feed, antes de país, idioma da tela e disponibilidade da rede.

| Opção marcada | Título sem o termo | Título com o termo |
|---|---:|---:|
| Só Fontes, como nos 50 testes | 588 de 588 | 588 de 588 |
| Fontes e Artigos | 50 de 588 | 588 de 588 |
| Só Artigos | 0 de 588 | 588 de 588 |

Marcar **mais uma opção retira 538 publicações** do primeiro teste. Em 28 das 50 consultas nenhuma das fontes manteve a publicação neutra no modo combinado. Os números medem a regra de admissão, sem estimar a porcentagem de conteúdo irrelevante em uso real.

O exemplo mais claro é `earthquake`. Com inglês e Canadá, sobram duas fontes. A Seismological Society of America publica sobre sismologia. A outra, `earthquake-report`, está classificada em cinema e televisão e descreve enredos. Como o nome tem a palavra, ela passa à frente da sociedade científica. Só Fontes aceita uma notícia de cinema. O modo combinado recusa a publicação neutra de ambas, inclusive da sociedade. Para uma fonte do catálogo trazer uma matéria sem o termo nesse modo, a regra exige nome exato, palavras unidas ou a combinação de nome e etiqueta. Uma entidade especializada pode publicar “Magnitude 6,2 no Pacífico” sem mencionar o termo.

O teste existente `testAFollowedTermHoldsWhatIsAboutIt` confirma que parte dessa diferença é intencional. Uma correção precisa preservar a possibilidade de acompanhar integralmente uma fonte. Eu ofereceria **Seguir o assunto** com exemplos de matérias e **Acompanhar estas fontes** com uma lista revisável. Na busca por assunto, nome, etiquetas, categoria e descrição dão pistas para escolher onde procurar. Uma menção casual na descrição é insuficiente para incluir toda a produção de uma fonte. Acompanhar integralmente uma fonte deve ser uma escolha explícita. Manteria a semântica das assinaturas existentes até o leitor editá-las.

*Código* · `SearchEngine.searchSources` 411–472 · `SearchExpression.isSubject` 92–101 · `FeedStore.smartFeedMatches` 7804–7866 e ordenação 8247–8253 · `SurfacePlanMigrationTests` 466–517.

### Como um resultado some ao ser seguido

| Cenário simulado, sem outras escolhas | Pares de tema e fonte elegíveis para consulta | Temas com zero fontes | Com uma | Com duas ou mais |
|---|---:|---:|---:|---:|
| Todo o catálogo, antes dos filtros | 588 | 0 | 1 | 49 |
| Países iniciais do Canadá, sem restringir idioma | 247 | 2 | 8 | 40 |
| Países iniciais do Canadá, inglês | 200 | 2 | 12 | 36 |
| Países iniciais do Brasil, sem restringir idioma | 247 | 2 | 7 | 41 |
| Países iniciais do Brasil, português | 4 | 46 | 4 | 0 |

Os dois cenários com idioma reproduzem os padrões de país e idioma correspondentes. A amostra usa termos de busca em inglês ou nomes internacionais e só pesquisa fontes. **46 de 50 não é uma taxa geral de falha do FeedMine.** A tabela mede fontes que a atualização pode consultar. Um artigo já armazenado pode ter idioma diferente, e uma fonte elegível pode estar fora do ar.

Na busca, o idioma ordena os resultados. No Smart Feed aberto, pode impedir a consulta à fonte. Em 145 dos 588 pares, a fonte não declara idioma. A busca permite investigar fontes assim, mas a atualização com idioma selecionado as descarta antes de conhecer o idioma da matéria. Em *Fado*, duas fontes em português ficam ocultas no cenário brasileiro porque as três fontes do tema pertencem a Portugal.

**Correção proposta** · Antes de seguir, mostrar quantas fontes da busca ficam disponíveis e explicar a primeira restrição que zera o conjunto. Por exemplo, “Fado tem 3 fontes. Duas estão em português e ambas ficam em Portugal, que está desativado.” Oferecer uma prévia limitada a esse feed e preservar os bloqueios explícitos. Quando o idioma da fonte for desconhecido, reservar uma pequena parte da consulta para verificar o idioma dos itens e aplicar a escolha do leitor à publicação. Se o idioma for obrigatório, mostrar só itens confirmados.

*Código* · `FeedStore` 2118–2128, 4214–4269, 4606–4657, 8137–8148 e 8168–8182 · `SourceRegistry` 131–161, 387–422 e 1031–1037.

## Falhas que eu corrigiria primeiro

**O que mudou depois do build 75.** O código local passou a aplicar os filtros da tela ao abrir e atualizar Smart Feeds, acrescentou o diagnóstico da busca e criou uma atualização específica no fim da lista. A interferência de filtros entre assinaturas aparece nesse novo caminho. A comparação pelo texto ao seguir, as diferenças de relevância entre os modos e a contagem repetida de itens já estavam no código do build 75.

### 1. Uma coleção pode receber milhares de fontes alheias ao tema

**Reprodução em Swift e rastreamento da tela.** Com inglês e Canadá, a consulta de faróis resolve uma fonte. A lista usada por “Collect these sources” fora da busca devolveu **10.909 fontes distintas**. A combinação Smart Feed e idioma já habilita o comando. Como o Smart Feed não é uma coleção, a tela usa todas as fontes ativas do catálogo filtrado. O diálogo mostra a quantidade e, se confirmado, salva uma a uma. Não criei uma coleção real.

**Correção** · Para assinaturas de fontes, apresentar apenas as fontes correspondentes e habilitadas. Para um assunto, oferecer as que contribuíram com resultados, com prévia e seleção. Usar a mesma lista de identificadores na contagem e na gravação. Salvar o lote em uma transação. Até existir uma lista correta, ocultar esse comando nesse contexto.

*Código* · `FeedScreen` 479–485, 1089–1144 · `FeedLoader.activeSources` 94–131 e `activeFilterCount` 253–261 · `FeedStore.presetSources` 5228–5240.

### 2. “Seguir este termo” pode abrir a assinatura errada

**Leitura do código.** O atalho abre a primeira definição com a mesma consulta escrita. Seguir “jazz” em Fontes e depois só em Artigos, ou em duas coleções, pode abrir a primeira versão. O outro caminho, “Save as Smart Bookmark”, cria uma nova definição sem a mesma verificação. Há ainda duas caixas que podem ser desmarcadas simultaneamente.

**Correção** · Montar uma única definição a partir do texto atual e comparar termos normalizados, exclusões, escopo, coleção e filtros que o leitor escolheu salvar. Compartilhar essa decisão entre os dois botões. Se já existir a mesma assinatura, abri-la. Se o escopo mudou, mostrar a diferença e permitir salvar uma variante. Desabilitar a ação quando não há escopo válido.

*Código* · `FeedScreen` 753–790 e 1155–1197 · `FeedStore.makeSmartFeedDefinition` 7639–7661 · `SmartFeedStore.createSmartFeed` 687–710.

### 3. O filtro de uma tela interfere na atualização de outra assinatura

**Reprodução isolada.** Deixei português ativo e pedi a atualização de outra assinatura cuja fonte era inglesa. Houve zero consultas e o resultado foi sucesso. O código captura os filtros da tela inclusive para assinaturas inativas. Quando não há lote para consultar, começa com sucesso e pode gravar uma atualização bem-sucedida. Quando simulei falha em todas as fontes, o retorno indicou falha, mas a data compartilhada de atualização avançou.

Outra divergência aparece ao salvar inglês e depois limpar o filtro atual. Em Só Fontes, foram consultadas as fontes inglesa e portuguesa. Em Só Artigos, só a inglesa. A gravação local aceita um artigo em português mesmo com inglês salvo. Os próprios testes preservam resultados de vários idiomas no armazenamento.

**Correção** · Separar a definição persistente dos filtros temporários da tela. Manter a leitura em vários idiomas no armazenamento quando o idioma for só um filtro visual. Se o leitor escolher restringir permanentemente, aplicar essa restrição em todos os caminhos. Nas atualizações de outras assinaturas, usar apenas a definição delas e os bloqueios persistentes. Registrar por assinatura a última tentativa, o último sucesso e o resultado da consulta. Distinguir “sem fonte elegível”, “falha”, “sem novidades” e “novos itens”.

*Código* · `FeedStore` 3629–3637, 6521–6554, 7644–7655, 7804–7866, 7936–7959, 8119–8255, 8313–8322 e 8357–8372 · `FeedStoreTests` 3166–3272 e 3881–3912.

### 4. Uma consulta anterior pode continuar mandando na tela

**Reprodução isolada com troca durante a resposta.** Comecei em inglês e troquei para português durante a consulta. Só a fonte inglesa foi chamada e o diagnóstico continuou em inglês. Em outro teste, troquei de um Smart Feed em atualização para outro já armazenado. A lista do segundo continha os itens corretos, mas o estado interno manteve o termo anterior no diagnóstico e o indicador de atualização ligado. Esse indicador impede a busca no fim da lista.

A proteção atual considera apenas o identificador na entrada. Outra chamada do mesmo feed pode sair com sucesso sem esperar a anterior. O encerramento da primeira pode modificar a tela nova. O estado só é inteiramente limpo ao sair da família de Smart Feeds.

**Correção** · Identificar cada operação pela assinatura, pela versão dos filtros e pela seleção atual. Aproveitar os contadores de versão já existentes. Validar esse contexto depois das esperas e antes de publicar itens, mensagens ou estado de carregamento. Compartilhar uma consulta idêntica em andamento. Se a seleção mudar, iniciar o trabalho que falta para a nova seleção. Permitir que uma resposta antiga alimente o armazenamento se continuar válida, sem alterar a página atual.

*Código* · `FeedStore.setPreset` 4979–5049 · `loadStoredSelection` 5210–5223 · `refreshSmartFeed` 8084–8102, 8255–8263, 8301–8312 e 8362–8371 · `appendNewSmartFeedItems` 8388–8404 · `loadMoreSmartFeedIfNeeded` 3475.

### 5. Desativar e reativar uma fonte nem sempre desfaz a mudança

**Reprodução isolada.** Desliguei a única fonte sem conexão. O armazenamento do Smart Feed ficou com zero itens, mas a tela conservou um item e terminou como pronta. Com duas fontes, desativei uma e depois a reativei. A outra continuou visível sozinha. O app descarta o vínculo com os itens ao desativar a fonte e a abertura só solicita atualização se a página inteira estiver vazia.

Há uma segunda barreira. A nova tentativa imediata de buscar uma fonte reativada passa pelo caminho antigo de rede sem identificar a ação do leitor. Com o motor principal ativo, esse caminho é recusado. Confirmei a decisão da proteção em isolamento.

**Correção** · Ocultar os itens de uma fonte desligada e preservar os vínculos enquanto forem válidos. Ao reativar, reconciliar primeiro o conteúdo local, mesmo sem conexão. Tratar o desligamento explícito como ação do leitor para permitir que o último cartão desapareça. Quando necessário, solicitar a fonte ao mesmo responsável pelas demais atualizações.

*Código* · `FeedStore` 4894–4909, 5324–5332, 7813–7815 e 8011–8064 · `FeedDisplayState` 188–200 e 681–684 · `RSSFetcher` 116–122 · `MainFeedRuntime` 399–402.

### 6. A prioridade das fontes cresce sem conteúdo novo

**Reprodução em SQLite.** Usei as instruções de `SmartFeedStore.cache` em memória. Mantive 2.000 itens recentes de uma fonte e 100 mais antigos de outra, todos dentro da janela de retenção. Reconstruí três vezes a mesma lista, sem novos itens.

| Reconstrução | Itens retidos | Pontos da fonte recente | Pontos da fonte dos 100 itens antigos |
|---|---:|---:|---:|
| 1 | 2.000 | 2.000 | 100 |
| 2 | 2.000 | 2.000 | 200 |
| 3 | 2.000 | 2.000 | 300 |

A cada reconstrução, os cem itens antigos voltam, somam pontos e saem pelo limite de 2.000. Com 2.001 itens já ocorre o erro. O controle com 2.000 manteve a pontuação. Mesmo no controle, a data da última correspondência avançou sem novidade. A ordem por afinidade usa esses dois dados para escolher quem será consultado primeiro.

**Correção** · Se a prioridade representa o conteúdo retido, calcular a contagem por fonte sobre os itens distintos após o corte. Se representar histórico, manter um registro de contribuições independente da lista exibida, com prazo definido. Em ambos os casos, reconstruir os mesmos dados precisa produzir as mesmas contagens e datas. A primeira opção é mais simples para este produto.

*Código* · `SmartFeedStore` em `UserStateStore` 609–611, 729–804 e 833–841 · `FeedStore` 7715–7734 e 8269–8299.

## Como melhorar descoberta, velocidade e continuidade

| Problema | Evidência | Mudança proposta |
|---|---|---|
| Só Artigos começa em fontes arbitrárias | Com quatro fontes sem histórico e limite de duas, a consulta por abelhas foi a cinema e futebol. A fonte sobre abelhas ficou de fora. A busca normal usa as fontes do assunto mesmo nesse modo. | Reutilizar a priorização de `searchOrder` para decidir onde procurar. Manter a exigência de que a matéria corresponda ao termo. Reservar parte das consultas para descoberta. |
| Uma coleção pessoal perde fontes externas | A única fonte da coleção correspondia pelo nome, mas não estava no catálogo. Só Fontes fez zero consultas. O caminho monta a lista de membros, busca nomes no catálogo e descarta a lista inicial. | Consultar os membros da coleção com seus próprios identificadores e metadados. Usar o mesmo conjunto na reconstrução local. |
| Exclusões cortam partes de palavras | `coffee -art` eliminou “Coffee cart”. O termo positivo usa limites de palavra e o negativo usa trecho literal. | Para a busca, aplicar a mesma regra de palavra ou frase nas duas direções. Preservar a semântica separada dos bloqueios de conteúdo. Testar frases, hifens, acentos e idiomas sem espaços. |
| A tela confunde fontes possíveis e consultadas | No ensaio de quatro fontes, o resumo indicou “bees: 0 → Search: 4” embora duas tivessem sido consultadas. Em Só Artigos, o primeiro zero representa uma etapa desligada. | Mostrar etapas ativas com contagens distintas de elegíveis, consultadas, respostas, falhas e itens aceitos. Oferecer ação específica para a primeira restrição que esvaziou o resultado. |
| O fim da lista pode ser anunciado cedo | A ausência de crescimento visível depois de uma tentativa basta para marcar o fim. Uma falha de rede ou cartões em preparação também podem produzir esse resultado. A atualização automática em primeiro plano pode substituir a fila inteira. | Reservar a substituição para mudança de seleção ou atualização manual. Acrescentar novidades sem deslocar a leitura. Distinguir espera, falha e esgotamento. Repetir a publicação quando a preparação terminar. |
| O motor principal e o agendador têm coberturas diferentes | Com o motor principal instalado, a tarefa do sistema segue para a manutenção do catálogo geral. A seleção explícita dos Smart Feeds vencidos fica no caminho alternativo. | Encaminhar as assinaturas vencidas ao motor responsável, com o mesmo orçamento e uma única consulta por fonte. Medir quantas foram efetivamente atendidas. |

Os três primeiros casos e os números da quarta linha foram reproduzidos em isolamento. As duas últimas linhas são riscos identificados na leitura do código. A entrega de tarefas em segundo plano pelo iOS e a rolagem em aparelho ainda precisam de teste.

*Código* · `FeedStore` 3436–3503, 4354–4379, 4426–4461, 6493–6499, 7921–7932 e 8183–8254 · `SearchEngine` 122–140 · `FeedPreset` 299–317 · `FeedLoader` 1212–1216 · `MainFeedRuntime` 451 e 1128–1130 · `V2FullRuntime` 1063–1083.

### Trabalho desperdiçado a cada atualização

Em execução otimizada no Mac, uma passagem completa de `sourceURLs` pelo catálogo levou em média **817 ms** nas 50 consultas. O trabalho de localizar as fontes pode ser repetido durante a atualização e na reconstrução da mesma assinatura. Essa passagem já ocorre fora da execução principal da interface.

Há outro custo na execução principal. O app filtra o conjunto geral de candidatos mesmo quando só Fontes está marcado e depois o descarta. No cenário canadense sem restrição adicional de idioma, verificar novamente 18.139 URLs habilitadas levou cerca de **304 ms**. A mesma decisão com os identificadores normalizados disponíveis levou cerca de **16 ms** por passagem. São medições de partes do algoritmo no Mac, sem rede, não tempos de abertura no iPhone.

Eu começaria pulando a construção do conjunto de Artigos quando ele está desligado. Depois, reutilizaria os identificadores já normalizados e a seleção da consulta até mudar catálogo, coleção ou definição. Aplicaria os controles de disponibilidade separadamente. O índice de busca existente pode acelerar a escolha de candidatos, desde que preserve fontes pessoais, termos unidos e o conjunto completo além das 200 linhas da tela.

## Uma regra comum para o app

A busca, a assinatura e a criação de coleção podem compartilhar o mesmo cálculo sem precisar ter telas iguais. O app já possui quase todos os dados necessários.

| Etapa | Pergunta que o código responde | Quem usa a resposta |
|---|---|---|
| Definição | Qual termo, quais exclusões e qual universo o leitor escolheu salvar? | Identificação da assinatura, edição e atualização |
| Seleção | Quais fontes correspondem e por qual motivo? Quais estão bloqueadas? | Prévia, contagem, diagnóstico e seleção de fontes para coleção |
| Consulta | Quais fontes já responderam, quais faltam e quais falharam? | Atualização manual, automática e fim da lista |
| Publicação | Este item pertence à assinatura? Passa pelos filtros atuais? A tela ainda mostra a mesma seleção? | Armazenamento, apresentação dos cartões e recuperação sem rede |

Assim, o diagnóstico consegue distinguir “encontrei três fontes, mas estão desativadas” de “consultei três fontes e nenhuma publicou sobre isso”. Cada mensagem leva a uma ação diferente.

## Ordem de correção e critérios para aceitar

1. **Garantir que a escolha seja respeitada.** A assinatura precisa abrir com o escopo correto. A prévia e a coleção gravada precisam conter os mesmos identificadores. No teste de faróis com inglês e Canadá, o total deve ser um.
2. **Isolar as atualizações.** Trocar de tema e idioma durante uma resposta lenta. O novo tema deve terminar com seus próprios resultados e indicadores. Uma assinatura inativa deve ser atualizada independentemente do filtro temporário da tela. Zero consultas e falha total não avançam a data de sucesso.
3. **Tornar os filtros reversíveis.** Desligar e religar a última fonte com e sem conexão. Repetir com uma segunda fonte visível. O estado inicial deve voltar sem exigir uma nova publicação. Uma fonte pessoal da coleção deve ser consultável.
4. **Corrigir a prioridade e o custo.** Repetir a reconstrução com 2.000, 2.001 e 2.100 itens. Comparar contagens e datas. Confirmar que Só Fontes não percorre a lista de Artigos e que o mesmo catálogo não é varrido duas vezes na mesma atualização.
5. **Validar relevância com exemplos positivos e negativos.** Para cada tema de teste, registrar quais fontes são especializadas, quais são ambíguas e quais matérias devem entrar. Medir quantas das primeiras dez publicações atendem à intenção e quantas fontes relevantes foram perdidas. Separar falta de cobertura, restrição escolhida e falha de rede. Manter os 50 arquivos originais como entrada fixa.

## Alcance da verificação

Usei o catálogo SQLite embarcado, as definições e as funções Swift do projeto. A comparação de busca reproduziu a consulta SQL e a filtragem local. Os casos de estado executaram os métodos de abertura, atualização, filtragem e decisão de exibição com rede e armazenamento simulados, sem a preparação real das imagens. O ensaio de prioridade executou separadamente o SQL do cache em uma base em memória. Nenhum dado do leitor foi usado.

O serviço de simuladores do Xcode estava indisponível. Não executei a suíte do iOS, a interface em aparelho ou a coleta de RSS ao vivo. As medições de cobertura descrevem o catálogo distribuído com esta versão e podem mudar depois de uma sincronização. A revisão não alterou o aplicativo nem os arquivos de teste.
