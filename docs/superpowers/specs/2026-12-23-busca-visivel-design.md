# Busca visível: desenho

Situação: construído em `feat/visible-search`.

## Por quê

A primeira coisa que uma pessoa nova fez no app foi buscar, e ela não obteve nada. Na 1.0 (60) a tela diz
"Nenhum resultado" enquanto ainda consulta as fontes. O leitor precisa ver a busca acontecendo.

## Decidido pelo dono do produto

- Só o catálogo do app. Nenhum buscador externo.
- O foco é a interface: como a busca é mostrada enquanto acontece.
- Fontes e podcasts são resultados próprios, e suas publicações são baixadas antes do toque.
- Um termo pode ser seguido.
- Tudo o que a busca consulta fica guardado no aparelho. Os jornais consultados enriquecem também o feed principal.

## A tela

1. **Ao digitar** (a partir de 2 letras, com pequena pausa): fontes e podcasts com aquele nome e matérias já
   guardadas aparecem sem apertar nada. A consulta online começa ao confirmar ou após 1 segundo sem digitar.
2. **Durante a consulta:** "Consultando 40 de 200 fontes", barra de progresso, nome da última fonte que respondeu e
   total de matérias achadas. Os números são sempre verdadeiros.
3. **Matérias** entram à medida que são achadas, no fim da lista. O que já está na tela nunca muda de lugar.
4. **Cartão de fonte:** "baixando publicações…" e depois "15 publicações prontas". São baixadas as 5 primeiras fontes.
   Tocar abre a página da fonte com o que já chegou.
5. **Fim:** "200 fontes consultadas" e o convite "Seguir este termo". "Nenhuma fala disso agora" só aparece aqui.
   Sem internet, a tela diz que buscou apenas no que está guardado.
6. Com "reduzir movimento" ligado, nada anima. O VoiceOver anuncia início, primeira matéria e fim.

## O que precisa mudar por baixo para a tela ter o que mostrar

- O filtro de idioma ordena os resultados da busca, mas não os esconde.
- As palavras são procuradas separadamente. Entre aspas, como frase exata.
- A busca e os termos seguidos leem os dois bancos: o do feed e o da busca online.
- Cada resposta baixada por uma busca fica no banco da busca. As dos jornais, e as de uma página de fonte, entram também
  no banco do feed, sem segundo pedido ao site e até as 20 publicações mais recentes por fonte, porque ele nunca apaga.
- As fontes achadas *por causa do termo* não entram no feed principal: no iPhone 14 Plus, depois de uma busca por "music",
  o feed virou uma lista de fontes de música. Elas ficam na busca, na página da fonte e no termo seguido.
- As fontes desligadas continuam fora do feed.
- Um termo seguido também recebe o que só o feed baixou.
- A consulta começa pelas fontes do assunto e depois pelas de notícia mais ativas, no idioma do leitor primeiro.

## Fora desta etapa

- Notificação do sistema para termos seguidos.
- Releitura mais frequente dos jornais pelo feed principal.

## Alternativas

- **Só trocar os textos da tela atual:** menor, mas continuaria parada até a primeira matéria e escondendo resultados.
- **Mostrar a busca como o próprio feed, em cartões grandes:** bonito, mas cabem duas matérias por tela, e o leitor
  não vê a quantidade chegando.
- **Lista ao vivo (proposta):** mostra progresso, fontes e matérias juntos, e reaproveita a tela de espera do feed.

## Pronto quando

- "Madonna", "Clint Eastwood" e "Clint Eastwood morreu" mostram o que está guardado, com o filtro em português.
- Em nenhum momento a tela diz que não há resultado antes de terminar.
- Tocar numa das 5 primeiras fontes, depois de pronta, abre a página já com publicações.
- O que os jornais responderam a uma busca está no banco do feed; o que as fontes do termo responderam, no da busca.
- Nenhuma linha visível muda de posição durante a consulta.
