# Linguagem visual na receita do feed: desenho

Situação: **aprovado em 28/12/2026**. Nada foi construído no app. Protótipo: `Artifacts/revista6/index.html` (só neste Mac).

## Por quê

O FeedMine entrega ao leitor os controles que outros produtos escondem. A receita aberta já diz **o que** entra no feed. Falta dizer
**como aparece**. O visual passa a ser parte da receita: dá para ver, editar, exportar, receber de um amigo e pedir a uma IA.

## Decidido pelo dono do produto

- O visual é configurável por inteiro, incluindo ficar nos cartões de hoje.
- As peças se combinam de forma ampla: conteúdo, fontes, cores, figuras, formatos, disposição.
- Precisa funcionar bem sozinho, com pouco esforço do leitor.
- A imagem pesa mais que a letra. Metadado nunca vira título. Formas não se repetem de modo cansativo.
- A revista pode buscar histórias bem à frente para montar uma página. O que já apareceu não se mexe.
- Uma fonte só, ou um filtro muito uniforme, também precisa ficar interessante.
- A abertura é forte, e depois o visual muda de ritmo. Dez minutos de impacto cansam.
- O aprendizado considera em que forma a história foi mostrada.
- Vale a regra da receita: só parâmetros. Histórico nunca entra no arquivo.

O resto deste documento é proposta minha, aberta a correção.

## O que existe hoje

- A receita aberta (`recipe-1.schema.json`, leitor, misturador, conversão) está no ramo `feat/1.0.1`, incompleta e fora do app
  distribuído. O schema não foi publicado. **Por isso o visual cabe na versão 1, sem quebrar receita de ninguém.**
- O leitor da receita recusa campo desconhecido. Um campo visual novo exige mudar o schema e o leitor juntos.
- O motor principal já grava, por cartão, o que foi visto, por quanto tempo, e o que foi aberto. Não grava a forma usada.
- O aprendizado conta só aberturas, e todas valem igual.
- O app não analisa imagens.

## Caminhos considerados

| Caminho | Ganha | Perde |
|---|---|---|
| Alguns temas prontos | Simples de construir e de escolher | O leitor escolhe, mas não cria. Não é uma linguagem |
| **Peças, regras e botões na receita (proposto)** | Quem não quer nada mexe em um botão; quem quer tudo escreve formas e regras. Dá para conferir antes de usar | Exige vocabulário bem descrito e um compositor testado |
| Layout livre, como HTML e CSS | Liberdade total | Risco ao importar, lentidão, acessibilidade frágil, revisão da Apple |

## A sintaxe

Um bloco `look` no topo da receita. Tudo é opcional. Uma faixa pode ter o seu, que substitui só os campos que declarar.
`rhythm`, `sets` e `variety` só existem no topo: descrevem o feed inteiro.

```json
"look": {
  "base": "magazine",
  "image": 0.6,
  "density": 0.5,
  "boldness": 0.6,
  "variety": 0.8,
  "rhythm": { "opening": 1, "rest": 0.4, "settleAfter": 4, "peakEvery": 7 },
  "sets": { "reach": 60 },
  "forms": { "plates": 1.5, "headline": -1 },
  "never": ["comic"],
  "rules": [ { "when": { "shows": ["face"], "picture": ["own"] }, "use": ["faces"] } ],
  "custom": {
    "faces": {
      "name": "Rostos", "arrange": "grid", "columns": 3, "count": 3,
      "picture": { "shape": "circle", "focus": "face" },
      "title": { "size": "small" },
      "background": "#f2c14e", "energy": 0.6,
      "needs": { "shows": ["face"] }
    }
  },
  "prefer": { "lead:picture": 0.6, "company:grouped": 0.3 }
}
```

### Quatro níveis de esforço

| Nível | O leitor faz | Campos |
|---|---|---|
| 1 | Escolhe um visual pronto | `base` e um conjunto de valores |
| 2 | Mexe em botões | `image`, `density`, `boldness`, `variety`, `rhythm` |
| 3 | Diz o que usar em cada caso | `forms`, `never`, `rules` |
| 4 | Cria formas | `custom` |

### Campos

| Campo | Significa |
|---|---|
| `base` | `cards`: os cartões de hoje, na ordem de chegada. `magazine`: o compositor escolhe entre as formas |
| `image` | 0 a 1. Quanto a imagem conduz |
| `density` | 0 a 1. Histórias por tela |
| `boldness` | 0 a 1. Força de cor, recorte e letra |
| `variety` | 0 a 1. Distância até uma forma voltar |
| `rhythm.opening`, `rest` | 0 a 1. Força do começo e do meio |
| `rhythm.settleAfter`, `peakEvery` | Em telas. Onde a abertura termina, e de quanto em quanto vem uma página forte |
| `sets.reach` | Quantas histórias à frente a revista pode olhar |
| `forms` | Peso de -3 a 3 por forma, como em `prefer`. Nunca exclui |
| `never` | Formas que não aparecem |
| `rules` | Quando a história é assim, use uma destas formas. Vale a primeira que servir |
| `custom` | Formas novas, feitas de peças |
| `prefer` | Pesos por traço visual. É aqui que o aprendizado escreve |

Com `base: "cards"`, só aparecem o cartão e as formas chamadas por uma regra. Assim se fica no padrão e se muda um caso só.

### Condições de `when` e `needs`

As mesmas da receita (`topic`, `media`, `names`, `all`, `any`, `not`), mais o que se mede em cada história:

| Condição | Valores |
|---|---|
| `picture` | `own`, `repeated` (capa do programa), `none`, `small`, `poor`, `drawing` |
| `shape` | `tall`, `square`, `wide` |
| `shows` | `face`, `food`, `animal`, `landscape`, `building`, `book`, `vehicle`, `text` |
| `titleOver`, `titleUnder`, `longerThan` | caracteres e minutos |

### Peças de uma forma

| Peça | Valores |
|---|---|
| `arrange` | `stack`, `grid`, `mural`, `side`, `zigzag`, `cascade` |
| `count`, `columns`, `lead` | quantas histórias, colunas, e se a primeira é maior |
| `picture` | `false`, ou `shape` (`own`, `1:1`, `4:5`, `3:2`, `16:9`, `2:1`, `circle`, `arch`, `pill`), `focus` (`subject`, `face`), `size`, `frame` (`none`, `white`, `black`, `shadow`, `round`), `tilt` |
| `title` | `place` (`above`, `below`, `over`), `size` (`small` a `huge`, ou `descending`), `align` |
| `background` | `paper`, `picture`, `pair`, `black`, `white` ou uma cor. `pair`: cada história com a cor da própria foto, clara na primeira, escura na seguinte |
| `join` | como uma história passa à outra: `none`, `wave`, `scallop`, `diagonal`, `torn`, `fold`, `band`, `thread` |
| `measure` | `duration` desenha uma barra; `date` mostra o dia |
| `energy` | 0 a 1. Em que ponto do ritmo ela cabe |

As formas elaboradas (título por trás do assunto, texto em volta do objeto, estante, discos) vêm prontas e se usam pelo nome.
Elas não se escrevem com estas peças.

## Passagens entre histórias

Aprovado pelo dono do produto em 28/12/2026, depois de ver as formas montadas por regra com 374 histórias reais.

Uma história pode puxar a outra: uma onda, um fio, uma dobra, uma faixa. A passagem é uma peça (`join`), e se combina com o recorte da foto (`shape`) e com o
par de cores (`background: "pair"`). Assim o leitor e a IA também a usam em formas próprias.

**Doze formas novas, pelo nome:**

| Nome | Forma | Passagem | Em 40 histórias sorteadas |
|---|---|---|---|
| `orbit` | Órbita: foto em círculo, linha que chega ao recorte da seguinte | `thread` | 80 de 80 |
| `flight` | Voo: recorte sobre círculo de cor, faixa, foto rasgada | `band`, `torn` | 78 de 80 |
| `tide` | Maré: recorte em uma cor, paisagem, número do título | `torn` | 46 de 80 |
| `skylight` | Claraboia: foto em arco e foto em círculo | `none` | 58 de 60 |
| `counterpoint` | Contracanto: duas cores da mesma foto | `wave` | 60 de 60 |
| `on-a-wire` | No fio: um fio por três histórias | `thread` | 58 de 60 |
| `herbarium` | Herbário: foto em pílula | `scallop` | 59 de 60 |
| `seam` | Costura: faixa com o título saindo da foto | `band` | 59 de 60 |
| `turned-page` | Virada: canto dobrado | `fold` | 60 de 60 |
| `crossroads` | Encruzilhada: podcasts em blocos | `diagonal` | 59 de 60 |
| `staff` | Pauta: episódios de uma fonte; a nota mostra a duração | `none` | só uma fonte |
| `spool` | Carretel: idem; o rolo mostra a duração | `thread` | só uma fonte |

Penumbra, Gravura e Isóbaras são variações de `orbit`, `flight` e `tide`, escolhidas pelo material. Prato duplo, Correio, Lado B, Sessão dupla, Veneziana, Oficina,
Calendário e Capitular dão desenho novo a `plates`, `postcards`, `records`, `film-strip`, `cover-mosaic`, `series`, `ledger` e `headline`.

Regras que o teste ensinou:

- Só se corta foto sem rosto e sem texto. Nas outras formas ela aparece inteira.
- Recorte do assunto só quando é uma peça só, não encosta no alto nem nos dois lados, tem 260 px ou mais e a foto não tem texto.
- Documento, placa, captura de tela e foto com mais de 30% de uma cor só não abrem uma página.
- A cor sai da foto. Foto cinza usa papel e laranja. Letra com contraste de pelo menos 4,5.
- Itálico no título inteiro ou onde ele já se divide (dois-pontos, travessão, aspas). Nunca numa palavra solta.
- Nenhum enfeite sem função. Linhas paralelas só onde medem algo.
- Histórias de fontes diferentes, salvo em feed de uma fonte. O número grande só quando está no título e não é ano nem número de episódio.
- A passagem é desenho: não recebe toque nem leitura em voz alta, e nunca escolhe histórias por parecerem ligadas.
- Duas formas com a mesma passagem ficam longe uma da outra, como se fossem quase a mesma forma.

## Notícia grave

Morte, guerra, violência, desastre e doença não recebem festa. O app reconhece essas histórias por palavras do título e do resumo, nos idiomas em que ele existe. Uma
história grave só entra em forma sóbria: papel, preto ou branco, foto inteira, sem inclinação, sem cor viva, sem passagem e sem recorte. Vale também
para formas próprias e para regras do leitor: a forma perde esses efeitos, não a história. Na dúvida, sóbria. Idioma sem lista não é marcado, e a edição diz isso.

Teste com uma lista curta em português, inglês e espanhol nos mesmos 374 títulos: 12 marcados, 9 com razão. Os três enganos ("Gears of War", por exemplo) custam só
uma página mais quieta. Quantas escaparam ainda não foi contado.

## Como o material certo é encontrado

O protótipo anterior acertava porque eu escolhi o material. A regra agora é: **o assunto da fonte sugere, a foto confirma, e na
dúvida vale uma forma geral.**

1. **A imagem é da história?** Compara com as outras da mesma fonte. Se repete, é capa do programa.
2. **Aguenta crescer?** Tamanho, texto dentro, desenho simples.
3. **O que mostra?** Reconhecimento da Apple, no aparelho: rosto, comida, animal, paisagem.
4. **Onde cabe o título?** Área calma, posição do rosto e do assunto.
5. **O texto:** tamanho do título, duração, data.

Teste do passo 3, no Mac, com 13 fotos próprias de fontes de comida: seis confirmadas, todas de comida. O prédio que tinha virado "prato" foi
recusado. Um macarrão também foi, por erro. A amostra é pequena, e errar para o lado da forma geral é o erro barato.

A análise roda quando a imagem é baixada e fica guardada com ela. Se não ficar pronta a tempo, a história entra em forma geral. Nenhum
cartão muda depois de aparecer.

## Material uniforme

Antes de compor, o app mede o quanto o material é igual em quatro eixos: fonte, assunto, formato e tipo de imagem. Quando mais de 70% é igual em um
eixo, ele deixa de contar como variedade, e o compositor usa os outros.

| Situação | O que muda |
|---|---|
| Uma fonte só | O nome vai para o topo e sai das páginas. A regra de não repetir fonte é desligada |
| Mesma capa em tudo | A capa aparece de vez em quando, pequena. Título, duração e data criam a diferença. A cor ganha tons |
| Só vídeos em pé | Cartaz, escada, mural, rostos |
| Só fotos | Muda a escala: página inteira, detalhe, mural, ensaio |
| Sem imagem | Hierarquia de títulos, colunas, começo do texto, datas |
| Poucas histórias | Formas de uma ou duas. A página não espera completar um conjunto |

Testado com quatro fontes reais:

| Fonte | Histórias | Páginas | Formas diferentes |
|---|---|---|---|
| Canal de vídeo | 15 | 8 | 8 |
| Podcast de capa única | 26 | 9 | 8 |
| Fonte de fotos | 26 | 15 | 13 |
| Revista literária, quase sem imagem | 30 | 13 | 10 |

## Cadência

Cada forma tem uma energia. O ritmo diz quanta energia cabe em cada ponto da rolagem: forte na abertura, desce aos poucos, descansa, e de tempos
em tempos sobe. Cada trecho de doze telas favorece um grupo de formas, e algumas só estreiam mais tarde.

Impacto medido na página pronta, com as mesmas 374 histórias (0 a 1; área da maior imagem, cor e letra):

| | Abertura, 4 telas | Meio, telas 9 a 60 |
|---|---|---|
| Revista 5 | 0,51 | 0,44 |
| Agora | 0,51 | 0,32 |

A fórmula do impacto é minha. Ela compara versões; não prova que cansa menos. Isso só o uso diz.

## Aprender com a forma

1. **Gravar a forma** no cartão publicado. Com o que já se grava, sabe-se o que foi visto e aberto em cada forma.
2. **Comparar o comparável.** Uma foto de tela inteira ganha mais toques só por ser grande. A comparação é entre histórias do mesmo
   assunto, formato e tipo de imagem, e desconta o espaço ocupado.
3. **Aprender traços, não formas.** São poucos: imagem ou letra conduz (`lead`), grande ou pequena (`size`), sozinha ou em grupo (`company`), forte ou quieta
   (`tone`).
4. **Experimentar um pouco.** Uma página em dez usa a segunda melhor forma. Sem isso não há com o que comparar.
5. **Corrigir o gosto por assunto.** Abrir uma história discreta, no meio de uma lista, diz mais do que abrir a que tomava a tela.
6. **Premiar leitura, não só toque.** Abrir e voltar logo não conta a favor.

Por que traços: para distinguir 5% de 10% de abertura são precisas cerca de 430 exibições de cada lado; de 5% para 7,5%, cerca de 1.500. Com dezenas
de formas e 18 assuntos, uma pessoa sozinha nunca chegaria lá.

O resultado é só o novo número em `look.prefer`, visível e editável. Segue a regra já aprovada: ligar é opção do leitor em cada feed, e
receita recebida começa desligada.

## Casos difíceis

| Caso | Tratamento |
|---|---|
| Imagem com texto dentro | Nunca é cortada |
| Letra grande do sistema | Uma coluna, sem texto sobre imagem |
| VoiceOver | Lê na ordem da página: título, fonte, duração |
| Cor sem contraste | O app corrige a letra e avisa na edição |
| Sem rede | Usa o que está guardado. Sem imagem, vale a forma sem imagem |
| Título longo ou em outro alfabeto | A forma declara o tamanho que aceita. Árabe e hebraico espelham |
| Regra que nada satisfaz | Vale a escolha normal, e a prévia avisa |
| Campo errado | A receita não entra. A mensagem diz o lugar e os valores que servem |
| Notícia grave | Forma sóbria, sempre |
| Misturar receitas | O visual de cada faixa acompanha a faixa. O do topo vem da receita com maior parte |
| iPad | A mesma composição, com mais colunas. A desenhar |

Limites: 20 formas próprias, 30 regras, alcance de 120 histórias. Sem endereço externo, sem código.

## Fora do escopo

Animação, fontes tipográficas do leitor, editor de arrastar, análise de imagem em servidor.

## Seria fracasso, mesmo funcionando

O leitor não conseguir voltar aos cartões com um toque; uma regra ser ignorada em silêncio; o feed abrir ou rolar mais devagar; o visual
aprender a arrancar toques em vez de mostrar melhor.

## Etapas

1. **Terminar a receita** no ramo dela (tarefas 10 a 13) e juntar com as mudanças locais em Smart Feeds.
2. **Compositor e sintaxe:** puro, no pacote, com `base: "cards"` igual ao app de hoje.
3. **Fatos das imagens:** análise ao baixar. Medir tempo e bateria no iPhone 14 Plus antes de seguir.
4. **Formas:** primeiro as feitas de peças, depois as elaboradas.
5. **Telas:** visuais prontos, botões, prévia, texto. O schema e o pedido à IA explicam o visual.
6. **Aprendizado:** gravar a forma desde a etapa 2, ajustar só depois de haver dados.

## Como saber que funciona

- Exportar, importar e exportar de novo dá o mesmo arquivo.
- `base: "cards"` mostra as mesmas histórias, na mesma ordem, que o app de hoje.
- A mesma receita com as mesmas histórias dá a mesma página.
- Nenhuma história perdida ou repetida; nenhuma forma duas vezes seguidas, salvo por regra ou falta de opção.
- Fontes de um tipo só passam por pelo menos seis formas em 26 histórias.
- A abertura do feed e a rolagem não ficam mais lentas no iPhone 14 Plus.
- Pedidos visuais em palavras, dados a IAs que só leram o schema, geram receitas válidas em até duas tentativas.

## O que o protótipo não tem

Aprendizado, `look.prefer`, visual por faixa, iPad e acessibilidade. As fotos foram analisadas antes, no Mac. O corpo de texto é exemplo.

## Quem já usa o app

Decidido em 28/12/2026: instalação nova abre na revista. Quem atualiza continua nos cartões e recebe um convite, uma vez, com prévia do
próprio feed.
