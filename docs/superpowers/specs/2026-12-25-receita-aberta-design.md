# Receita aberta de feed: desenho

Situação: aprovado em 25/12/2026. Nada foi construído. Para depois da 1.0.1.

## Por quê

O leitor é dono do próprio algoritmo. Ele pode ver, editar, guardar, compartilhar, receber de um amigo e recombinar,
à mão ou com a IA que preferir.

## Decidido pelo dono do produto

- O algoritmo é um arquivo aberto, em formato popular, que se importa, exporta e edita.
- Serve tanto para edição manual quanto para qualquer IA, com a complexidade que a pessoa quiser.
- O caminho é a receita declarativa com faixas.
- Smart Feeds fazem parte.
- O schema é a peça central: tão detalhado que uma IA entenda o algoritmo com profundidade só por ele.
- O algoritmo são os parâmetros do feed, e só eles. O arquivo não diz se um valor veio de aprendizado ou da mão do leitor,
  nem justifica nada.
- Histórico e decisões do leitor são outra coisa. O feed é o resultado deles, e o arquivo leva o resultado.

O resto deste documento é proposta minha, aberta a correção.

## Objetivos

1. Uma receita exportada e importada em outro aparelho produz o mesmo algoritmo. Os cards variam com as notícias.
2. Quem não programa cria uma receita com sua IA, sem conta, API nem editor de Atalhos.
3. Duas receitas se combinam em uma terceira, que se edita como qualquer outra.
4. Os presets do app são receitas que se abre, duplica e edita.

**Fora do escopo:** código executável, servidor ou conta do FeedMine, acompanhar as mudanças da receita de um amigo,
pontuação de cada post por IA.

**Seria fracasso, mesmo funcionando:** a pessoa importar uma receita e não entender o que mudou; uma regra ser ignorada
em silêncio; o feed ficar mais lento; o arquivo carregar qualquer coisa que não seja parâmetro do feed.

## Caminhos considerados

| Caminho | Ganha | Perde |
|---|---|---|
| Exportar o Composer | Rápido | Só idiomas, descoberta, mídia e mais/menos por tema |
| **Receita com faixas (escolhido)** | Flexível, legível, verificável antes de rodar | Exige generalizar a mistura e criar um validador |
| Scripts em JavaScript | Liberdade total | Lentidão, risco ao importar, exposição na revisão da Apple |

JSON em vez de YAML: as IAs o escrevem bem, um esquema público o valida e o Swift o lê sem biblioteca nova. O OPML segue
para listas de fontes.

## O schema

Arquivo: `recipe-1.schema.json`. É um JSON Schema, em inglês, e é ao mesmo tempo o manual e a regra. A IA lê o mesmo texto que o
app usa para validar, então os dois não divergem.

Ele explica:

- o que é o FeedMine e como uma receita vira página, passo a passo;
- como transformar um pedido em receita, e como alterar uma sem mexer no que não foi pedido;
- para cada campo: o que significa, que efeito tem, quando usar, quando não usar e o erro comum;
- como os campos se combinam, com exemplos;
- como combinar duas receitas sem que uma vaze na outra;
- os valores reais do catálogo, com a quantidade de fontes, também por idioma: 17 temas, 56 subtemas, 101 países e territórios, idiomas, formatos;
- o que uma receita **não** consegue dizer (tom, qualidade do texto, duração), para a IA avisar em vez de inventar;
- quatro receitas completas.

O vocabulário e as contagens são gerados a partir do catálogo por um script, e refeitos quando o catálogo muda. As
explicações são escritas à mão. Um teste confere que o schema e o validador do app aceitam e recusam as mesmas receitas.

Compacto, tem cerca de 48 mil caracteres, o que cabe em uma conversa. O endereço público é
`feedmine.app/schema/recipe-1.json`, para as IAs que abrem links.

## O arquivo

```json
{
  "format": "feedmine.recipe",
  "version": 1,
  "name": "Manhã sem barulho",
  "languages": ["pt", "en"],
  "lanes": [
    { "name": "Ciência", "share": 45,
      "from": { "topic": ["technology-science"], "minQuality": 85 } },
    { "name": "Brasil", "share": 30,
      "from": { "all": [ { "region": ["countries/brazil"] },
                         { "not": { "topic": ["sports"] } } ] },
      "exclude": { "words": ["BBB"] } },
    { "name": "Baleias", "share": 15,
      "from": { "about": ["baleia", "whale"] } },
    { "name": "Minhas fontes", "share": 10,
      "from": { "sources": ["https://exemplo.com/feed.xml"] } }
  ],
  "prefer": { "nature:evergreen": 1.2, "media:video": -0.8 },
  "discovery": 0.5,
  "exclude": { "matching": { "topic": ["religion-spirituality"] },
               "words": ["horóscopo", "cupom"] }
}
```

### Faixas

- `share` é um peso relativo, não precisa somar 100. Com 45, 30, 15 e 10, a primeira leva 45% dos cards.
- `from` escolhe o que entra. Condições no mesmo objeto valem juntas; `all`, `any` e `not` combinam, até 5 níveis.
- Condições de fonte: `names` (publicações pelo nome, procuradas no catálogo), `topic` (inclui subtemas), `tags`, `region`, `language`, `media`, `nature`, `activity`,
  `minQuality`, `sources`.
- Condições de post: `about` e `maxAgeHours` (só o que saiu nas últimas horas). `about` é uma lista de termos em que basta um,
  e é o Smart Feed. Compara palavras inteiras, sem ligar para maiúsculas e acentos. Olha título e resumo e aceita também
  as fontes dedicadas ao termo.
- `exclude` tira por palavra (`words`) ou por condição (`matching`: tema, país, formato, publicação).
- Uma faixa pode ter `exclude`, `languages` e `discovery` próprios. O `exclude` do topo vale para o feed inteiro.
- Um post que cabe em duas faixas vai para a primeira. A ordem do arquivo é a prioridade.
- Faixa vazia cede sua parte às outras, em proporção, e a tela diz que ela está vazia.
- Valem sempre, fora do arquivo: fontes desligadas pelo leitor, filtros de conteúdo dele, não repetir o que já foi visto
  e uma fonte nunca seguir a si mesma.

### Preferências

- `prefer` é uma lista de pesos de -3 a 3. Eles escolhem **quais fontes vêm primeiro dentro de cada faixa** e nunca mudam o
  `share`. Uma faixa pode ter `prefer` próprio, somado ao do topo.
- `discovery`, de 0 a 1, diz quanto o feed se afasta dessas preferências.
- Há um número por preferência, e ele é o valor que o motor usa. Mudar ou apagar uma linha muda o feed, e nada mais
  guarda o valor antigo.

### Algoritmo e histórico, separados

- **Algoritmo:** o arquivo acima. É tudo o que define aquele feed, e tudo o que se exporta.
- **Histórico:** o que se abriu e se respondeu. Fica no app, fora da receita, e não há opção de incluí-lo.
- Aprender é o app ajustar os pesos de `prefer` a partir do que se abre, como o leitor faria à mão. O resultado é só o novo
  número.
- Ligar ou desligar esse ajuste é uma opção do leitor em cada feed, fora do arquivo. Em uma receita recebida começa
  desligado: ela fica como veio até a pessoa decidir.

## Recombinar

1. **Misturar:** escolher duas ou mais receitas e a parte de cada uma (60% minha, 40% da Ana). As faixas entram com o
   `share` ajustado para isso. O `exclude`, o `prefer` e os idiomas de cada uma acompanham
   as próprias faixas.
2. **Pegar uma faixa:** copiar uma faixa de uma receita para outra.
3. **Pegar as preferências:** aplicar o `prefer` de uma receita a outra, substituindo ou misturando pela média ponderada.
4. **Pedir à IA:** mandar as duas receitas com o pedido em palavras.

O resultado é uma receita nova. As originais nunca mudam.

## Smart Feeds

- Um Smart Feed é uma receita de uma faixa só, com `about`. Os atuais passam a ser exportáveis assim, com região, tema,
  idioma e palavras excluídas.
- Se o Smart Feed usa uma coleção, a exportação leva a lista de fontes dela, porque o número interno não significa nada
  em outro aparelho.
- Hoje ele exige todos os termos. Exportado, cada termo exigido vira uma condição `about` dentro de `all`.
- Um tema seguido pode virar uma faixa no meio de um feed maior, o que hoje é impossível.

## As telas

**Criar com IA**

```
O que você quer no seu feed?
[ Ciência sem hype, um pouco de Brasil, nada de crime ]
( ) Começar do zero   (•) Começar deste feed

[ Copiar pedido ]   [ Colar resposta ]
```

O pedido copiado leva a descrição, o schema inteiro e, se escolhido, a receita atual. O texto em volta do JSON
da resposta é ignorado.

**Antes de salvar**, para qualquer receita que chega

```
Manhã sem barulho
45%  Ciência         412 fontes
30%  Brasil          980 fontes
15%  Baleias         23 matérias guardadas
10%  Minhas fontes   1 fonte nova, ainda não verificada
Prefere: textos atemporais. Evita: vídeo

[ exemplos de cards ]
[ Salvar como novo feed ]   [ Editar ]
```

Os números acima são ilustrativos. **Editar** abre faixas com controles de proporção e, para quem quiser, o texto JSON.

## Entrar e sair

- Entra por colar, abrir arquivo e folha de compartilhamento. Sai por copiar, arquivo e folha de compartilhamento.
- Extensão própria `.feedmine`, com conteúdo JSON puro, para o iPhone saber abrir. Arquivos `.json` também são aceitos.
- O backup completo passa a incluir os feeds do leitor. Hoje não inclui.

## Regras de segurança e clareza

- Importar nunca substitui um feed nem o ativa sem toque.
- Só entram endereços http e https. Fonte fora do catálogo é verificada e confirmada uma a uma ou todas juntas.
- Limites: 1 MB, 50 faixas, 500 endereços, 200 palavras por lista. São ajustáveis.
- Campo desconhecido ou versão mais nova: a receita não entra, e a mensagem diz onde está o problema, em texto que se pode
  colar de volta na IA. Não há campo para comentários ou justificativas.
- Nome em `names` que não está no catálogo aparece na prévia como não encontrado, e o resto da receita segue valendo.
- Em receita já salva, um tema que deixou de existir aparece como faixa vazia, com nome. Ao importar, tema desconhecido é erro,
  com o lugar indicado.

## O que o teste com IA ensinou

Dado só o schema a uma IA sem contexto, um agente novo por pedido, com pedidos em cinco idiomas. As receitas foram conferidas
contra o schema e contra o catálogo. Mudou por causa disso:

- `names` não existia: quem pedia Quanta, Aeon e 99% Invisible, as três no catálogo, não tinha como recebê-las.
- `exclude.matching` não existia: "religião nunca" tinha de ser repetido em cada faixa.
- "Fonte dedicada" a um termo não estava definida, e seis das dez primeiras respostas apontaram isso.
- A primeira versão de `names` levou a IA a dar 40% de um feed a dois sites lembrados de memória, fora do catálogo. O schema
  agora proíbe, e a prévia precisa mostrar faixa vazia com destaque.

Limite: foram modelos Claude, dentro do app. Faltam outras IAs e o uso por colagem em uma conversa.

## O que muda por baixo

- **Mistura:** `FeedLane` e `LaneTurns` já alternam assuntos por proporção, mas `Showcase` fixa os números e só o High
  Quality usa. A faixa passa a vir da receita. `every` é um inteiro, então a proporção precisa de uma forma mais fina.
- **Tema da fonte:** o catálogo traz tema e subtema de cada fonte, mas o app não os lê e deduz o tema por palavras. A receita
  exige ler `feedmineTopic` e `feedmineSubcategory`, senão "Ciência" no schema e no feed seriam coisas diferentes.
- **Fontes pelo nome:** procurar no catálogo pelo título, sem maiúsculas, acentos nem o que vem depois de um separador.
- **Palavras excluídas:** o filtro de hoje procura pedaços de palavra ("gol" também tira "golpe"). A receita usa palavra
  inteira.
- **Formato excluído:** hoje o Composer tira um formato com peso -3. Na receita, `prefer` nunca remove; a conversão usa `not`.
- **Faixa por post:** hoje a faixa depende só da fonte. `about` exige decidir por post e gravar a faixa publicada, para as
  proporções continuarem certas ao reabrir o app.
- **Busca de conteúdo:** a fila de aquisição já ordena por faixa e passa a usar as da receita. Uma faixa `about` consulta
  primeiro as fontes dedicadas ao termo.
- **Smart Feeds:** usam o motor antigo. Migram para o novo depois que `about` funcionar nele; até lá, só exportam e
  importam receitas de uma faixa.
- **Identidade da página:** o conteúdo da receita entra na identidade do plano. Mudou a receita à mão, a página é
  recomposta. Um ajuste vindo do que se abriu só vale na próxima vez que o feed abrir, para não mexer no que se está lendo.
- **Um só conjunto de parâmetros:** hoje um feed do Composer é gravado em duas partes, as escolhas e o perfil, e o perfil
  leva dentro a lista do que se abriu. Passa a haver uma receita, e a lista vai para um registro à parte.
- **Peso final:** hoje o motor reduz cada peso conforme quantas vezes o sinal apareceu. Essa conta passa a ser feita ao
  aprender, e a receita guarda o número pronto. Na conversão, os feeds atuais mantêm a mesma ordem de preferência;
  a quantidade de cada tema fica próxima, não idêntica.
- **Composer:** abre lendo a receita. Assim deixa de existir o caso em que aprender apaga o registro das escolhas
  (`learnCuratedPreference` salva sem passar a receita, visto na leitura do código).

## Etapas

1. **O arquivo:** schema, gerador do vocabulário, validador, um só conjunto de parâmetros, exportar e importar os feeds e Smart Feeds de
   hoje.
2. **O motor:** faixas vindas da receita, prévia, "Criar com IA" e misturar. Aqui a promessa fica completa.
3. **O editor:** faixas na tela, presets do app como receitas, Smart Feeds no motor novo.
4. **A comunidade:** exemplos e galeria no feedmine.app, criação direta pelos atalhos do Claude e do ChatGPT.

As etapas 1 e 2 saem juntas para o leitor. A 1 sozinha só importaria receitas simples.

## Como saber que funciona

- Exportar, importar e exportar de novo dá o mesmo arquivo.
- Dois feeds com os mesmos parâmetros, um aprendido e outro escrito à mão, exportam o mesmo arquivo, salvo o nome.
- A abertura atual, escrita como receita, mantém as proporções de hoje em uma rolagem longa. O que ela não conseguir dizer
  (a lista de assuntos estreitos, por exemplo) aponta o que falta no formato.
- Em uma rolagem de 100 cards com conteúdo suficiente, cada faixa fica a até 5 pontos do seu `share`.
- Dez pedidos reais, em três IAs que só receberam o schema, geram receita válida em até duas tentativas. Uma pessoa confere
  se cada receita faz o que foi pedido, porque válida não quer dizer boa.
- A abertura do feed não fica mais lenta no iPhone 14 Plus.

## Deixado para quem construir

Nomes de tipos, forma exata do armazenamento, aparência final das telas e texto do pedido à IA.
