# Linguagem visual na receita: plano de construção

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** o leitor escolhe, edita e compartilha como o feed aparece, dos cartões de hoje a formas próprias, por um bloco `look` na receita.

**Architecture:** `look` é lido e escrito junto com a receita. Um compositor puro, em `FeedDomain`, recebe histórias com seus fatos e devolve
páginas; o motor publica essas páginas e grava a forma junto de cada cartão, como já faz com a faixa. A tela só desenha o que foi gravado. Sem
`look`, ou com `base: "cards"` sem regras, o compositor não roda.

**Tech Stack:** Swift 6, SwiftUI, GRDB, Vision, XCTest, Python 3 (schema). iOS 18.0.

**Spec:** `docs/superpowers/specs/2026-12-28-linguagem-visual-design.md`

**Referência visual:** `docs/superpowers/plans/linguagem-visual/prototipo.js` e `.css`. Cada forma tem ali o nome (`KEY`), a escolha do
material (`pick`) e o desenho (`h`). É referência de aparência e de pesos, não de estrutura. A página com fotos está em
`Artifacts/revista6/index.html`, só no Mac do dono do produto.

## Global Constraints

- A receita tem só parâmetros. Nunca histórico, justificativa ou marca de "aprendido". Tudo que se conta fica no aparelho.
- Campo desconhecido é erro com lugar e valores que servem. Regra sem material avisa. Nada é ignorado em silêncio.
- `look` entra na versão 1 do formato, que ainda não foi publicada.
- Limites: 20 formas próprias, 30 regras, alcance de 120 histórias. Sem endereço externo, sem código.
- Nenhum cartão muda depois de aparecer.
- Imagem com texto dentro (`textShare >= 0.03`) nunca é cortada nem recebe título por cima. Metadado nunca vira título.
- `FeedDomain` importa só Foundation. Conferir com `scripts/verify-runtime-v2-boundaries.sh`.
- Nunca rodar `xcodegen`. Arquivo novo do app entra à mão no `project.pbxproj`, 4 entradas.
- Simulador só `FeedMine Bench`; aparelho só o iPhone 14 Plus. Um `xcodebuild` por vez.
- Chaves (`AuthKey_*.p8`, `private_keys/`) nunca entram no git. Schema, site e App Store: só com o sim do dono do produto.
- Texto novo de tela vai para `Localizable.xcstrings` em todos os idiomas que o app já tem.

Comandos usados abaixo:

- **PACOTE** `<Classe>`: `swift test --package-path Packages/FeedRuntimeV2 --disable-swift-testing --filter <Classe>`
- **APP** `<Classe>`: `xcodebuild test -project feedmine.xcodeproj -scheme feedmine -destination 'platform=iOS Simulator,name=FeedMine Bench' -derivedDataPath .build/jump-dd COMPILER_INDEX_STORE_ENABLE=NO -only-testing:feedmineTests/<Classe>`

## Review Focus

- Receita recebida cita em `rules` uma forma própria que não veio junto: erro com o lugar, nunca página vazia. (Tarefa 2)
- A foto não baixou, ou a análise não ficou pronta: a história aparece em forma sem foto ou geral, na hora. (Tarefas 4 e 7)
- O leitor troca de visual no meio da leitura: o que já passou não se mexe e o lugar da rolagem é mantido ao voltar. (Tarefa 9)
- Fonte com uma ou duas histórias: página curta e bonita, sem esperar completar conjunto. (Tarefa 4)
- Letra grande do sistema ligada com uma página já publicada em conjunto: vira uma coluna, nenhuma história some. (Tarefa 8)

## Decisões deste plano

O desenho não fixava estes pontos. São escolhas minhas.

1. **Visual do app.** Uma fonte aberta, um filtro ou uma busca não têm receita. Existe um visual do app, em Ajustes, e ele vale para todo feed
   cuja receita não traz `look`.
2. **Visual por faixa** aceita tudo, menos `rhythm`, `sets` e `variety`: esses três descrevem o feed inteiro. Uma página só junta histórias
   de mesmo visual.
3. **Alcance.** O motor publica 24 histórias por vez e abre com 5. Com revista, ele passa a oferecer `sets.reach` ao compositor, que
   publica páginas até completar o limite. O que sobra volta à fila. A abertura usa as 5 primeiras, para não atrasar.
4. **A forma é gravada por extenso** no cartão. Mudar ou apagar uma forma própria não altera o que já foi publicado.
5. **Leitura.** O app não grava hoje se uma história foi lida. Aqui, lida é aberta por 10 segundos ou mais.
6. **Contas do aprendizado** ficam em `OpenHistory`, ao lado da receita e fora dela, como as de hoje.
7. **iPad** fica para depois: até lá, a mesma coluna, centrada.

## Antes de começar

- [ ] Tarefa 10 do plano `2026-12-25-receita-aberta.md` terminada, revisada e medida. O visual se apoia no feed que corre pela receita.
- [ ] As mudanças locais de Smart Feeds em `fix/1.0.1-build75` gravadas pelo dono do produto e juntadas a `feat/1.0.1`. Seis arquivos mudaram nos
  dois lados: `FeedLoader`, `FeedStore`, `SearchEngine`, `UserStateStore`, `FeedScreen`, `FeedStoreTests`.
- [ ] Pelo menos 8 GB livres no Mac. Em 28/12/2026 havia 2.
- [ ] Trabalho em `feat/1.0.1`. As tarefas 11 a 13 da receita podem vir antes ou depois da Parte 1 daqui, nunca ao mesmo tempo.

## Arquivos

| Arquivo | Papel |
|---|---|
| `FeedDomain/Look/FeedLook.swift` | O modelo do bloco `look` |
| `FeedDomain/Look/LookReader.swift` | Lê e confere; usado por `RecipeReader` |
| `FeedDomain/Look/StoryFacts.swift` | O que se sabe de uma história e de sua foto |
| `FeedDomain/Look/PageForm.swift` | O que é uma forma, e as feitas de peças |
| `FeedDomain/Look/HouseForms.swift` | As formas elaboradas: material e energia, sem desenho |
| `FeedDomain/Look/PageComposer.swift` | Escolhe as páginas |
| `FeedMedia/PictureReading.swift` | Mede a foto com Vision |
| `FeedStorage/Publication/PictureFactsStore.swift` | Guarda as medidas |
| `FeedRuntime/Session/PageLayoutStep.swift` | Liga o compositor à publicação |
| `feedmine/Look/PageView.swift` | Desenha uma página publicada |
| `feedmine/Look/Forms/*.swift` | O desenho das formas elaboradas |
| `feedmine/Look/LookSettings.swift` | Visual do app, visuais prontos e convite |
| `feedmine/Look/LookEditorView.swift` | Escolher, mexer, ver e editar o texto |
| `feedmine/Look/LookLearning.swift` | As contas e o ajuste |

Os quatro primeiros grupos ficam em `Packages/FeedRuntimeV2/Sources/`, com testes em `Packages/FeedRuntimeV2/Tests/<Módulo>Tests/`.

---

# Parte 1: a linguagem

Ao fim: receitas com `look` são lidas, conferidas, gravadas e misturadas. A aparência do app não muda.

### Task 1: O modelo e a escrita

**Files:** Create `FeedDomain/Look/FeedLook.swift`; Modify `Recipe/FeedRecipe.swift`, `Recipe/RecipeWriter.swift`; Test `FeedLookTests.swift`

**Interfaces — Produces:**

```swift
public struct FeedLook: Hashable, Codable, Sendable {
    public enum Base: String, Codable, Sendable { case cards, magazine }
    public struct Rhythm: Hashable, Codable, Sendable { public var opening, rest: Double?; public var settleAfter, peakEvery: Int? }
    public struct Rule: Hashable, Codable, Sendable { public var when: StoryCondition; public var use: [String] }
    public var base: Base?
    public var image, density, boldness, variety: Double?
    public var rhythm: Rhythm
    public var reach: Int?                    // sets.reach
    public var forms: [String: Double]        // -3...3
    public var never: [String]
    public var rules: [Rule]
    public var custom: [String: CustomForm]
    public var prefer: [String: Double]       // -3...3
    public func filled(over base: FeedLook) -> FeedLook   // campo declarado vence; custom e forms somam as chaves
    public static let magazine: FeedLook, cards: FeedLook
    public var composes: Bool                 // false: cartões sem regra nenhuma
}
public struct StoryCondition: Hashable, Codable, Sendable  // topic, media, picture, shape, shows, names: [String];
                                                           // titleOver, titleUnder, longerThan: Int?; all, any: [Self]; not: Self?
public struct CustomForm: Hashable, Codable, Sendable      // name, arrange, count, columns, lead, picture, title, background, measure, energy, weight, needs, why
// FeedRecipe.look: FeedLook?   FeedRecipe.Lane.look: FeedLook?
```

`magazine`: image 0.6, density 0.5, boldness 0.6, variety 0.8, opening 1, rest 0.4, settleAfter 4, peakEvery 7, reach 60.
`prefer` aceita só: `lead:picture`, `lead:type`, `size:large`, `size:small`, `company:alone`, `company:grouped`, `tone:bold`, `tone:quiet`.

- [ ] **Step 1:** Testes que falham:

```swift
func testLookIsWrittenAfterPreferInTheManualsOrder()   // chaves de look na ordem da tabela do desenho; look depois de "exclude"
func testARecipeWithoutLookIsWrittenAsBefore()         // o digest de cada receita em RecipeFixtures/valid é o mesmo de antes desta tarefa
func testLaneLookReplacesOnlyWhatItDeclares() {
    let lane = FeedLook(image: 1).filled(over: .magazine)
    XCTAssertEqual(lane.image, 1); XCTAssertEqual(lane.density, 0.5)
}
func testCardsWithoutRulesDoNotCompose() {
    XCTAssertFalse(FeedLook.cards.composes); XCTAssertTrue(FeedLook.magazine.composes)
}
```

Guardar os digests atuais numa constante do teste **antes** de mudar o código.

- [ ] **Step 2:** PACOTE `FeedLookTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. Número `nil`, lista vazia e peso zero não são escritos, como no resto do `RecipeWriter`.
- [ ] **Step 4:** PACOTE `FeedLookTests|FeedRecipeTests`. Esperado: 0 falhas.
- [ ] **Step 5:** Commit `feat(look): the recipe holds how the feed looks`

### Task 2: Ler, conferir e explicar

**Files:** Create `FeedDomain/Look/LookReader.swift`; Modify `Recipe/RecipeReader.swift`, `scripts/recipe_schema.py`, `scripts/recipe_check.py`,
`feedmine/Resources/recipe-1.schema.json` (gerado); Test `LookReaderTests.swift`, `scripts/test_recipe_schema.py`, `RecipeFixtures/{valid,refused}/look-*.json`

**Interfaces — Consumes:** `FeedLook`. **Produces:** `RecipeReader.read` preenche `look`; `FormName.all: Set<String>`, os 49 nomes de `KEY` do
protótipo, mais `card`, `lead-and-list`, `duration-bars`, `dates`, `title-columns`, `mural`, `beside`, `tall-pair`, `quiet-photo`; em `FeedDomain/Look/FormName.swift`.

- [ ] **Step 1:** Um arquivo em `refused/` por caso, com a mensagem esperada no teste:

| Caso | Lugar | Mensagem contém |
|---|---|---|
| `"imagem": 1` | `look.imagem` | campos aceitos |
| `"image": 2` | `look.image` | `from 0 to 1` |
| `"forms": {"plates": 4}` | `look.forms.plates` | `from -3 to 3` |
| `"never": ["plate"]` | `look.never[0]` | `did you mean "plates"` |
| regra que usa forma ausente | `look.rules[0].use[0]` | `is not a form` |
| `"when": {"mood": []}` | `look.rules[0].when.mood` | campos aceitos |
| 21 formas próprias; 31 regras; `reach` 121 | cada um | o máximo |
| forma própria com nome de forma da casa | `look.custom.plates` | `already exists` |
| `"rhythm"` numa faixa | `lanes[0].look.rhythm` | `belongs to the whole feed` |
| `"background": "https://…"` | `look.custom.x.background` | `paper, picture, black, white` |

Em `valid/`: os seis visuais do protótipo (`VIS`), um visual por faixa, e o exemplo do desenho.

- [ ] **Step 2:** PACOTE `LookReaderTests` e `python3 scripts/test_recipe_schema.py`. Esperado: falham.
- [ ] **Step 3:** Implementar no mesmo andador (`Walk`) de `RecipeReader`, com as mesmas funções de lista, número e campo. As condições de `look`
  contam no limite de 300 da receita. Nomes aceitos em `rules` e `never`: da casa e os de `custom` do mesmo `look` ou do topo.
- [ ] **Step 4:** Descrever cada campo em `recipe_schema.py`, em inglês, no tom do schema atual: o que muda na tela, quando usar, um exemplo. Incluir
  a tabela das formas, com o material que cada uma pede. Gerar o schema.
- [ ] **Step 5:** Repetir o passo 2 e rodar `python3 scripts/recipe_check.py` sobre `valid/` e `refused/`. Esperado: os dois leitores concordam em todos.
- [ ] **Step 6:** Commit `feat(look): the look is read, checked and explained in the schema`

### Task 3: Misturar receitas com visuais

**Files:** Modify `Recipe/RecipeCombining.swift`; Test `FeedRecipeCombiningTests.swift`

- [ ] **Step 1:** Testes que falham:

```swift
func testEachLaneKeepsTheLookItHad()                 // faixa.look.filled(over: topo) desenha igual antes e depois da mistura
func testTheTopLookComesFromTheLargestPart()         // 60/40: rhythm, sets e variety da primeira; empate: a primeira
func testTwoFormsWithOneNameAreBothKept()            // "faces" diferentes viram "faces" e "faces-2", e as regras seguem a sua
func testFormsAlikeAreOne()
func testTooManyFormsSaysSo()                        // 21 depois de juntar: RecipeProblems, nada é cortado
```

- [ ] **Step 2:** PACOTE `FeedRecipeCombiningTests`. Esperado: falha.
- [ ] **Step 3:** Implementar: `look` do topo desce às faixas como `exclude` e `prefer` já descem, e o que todas dizem igual volta ao topo.
- [ ] **Step 4:** Repetir. Esperado: 0 falhas. Commit `feat(look): mixed recipes keep each lane's look`

---

# Parte 2: as páginas

Ao fim: a revista funciona com as formas feitas de peças, mas o visual do app continua em cartões e não há tela para trocar.

### Task 4: O compositor

**Files:** Create `Look/StoryFacts.swift`, `Look/PageForm.swift`, `Look/PageComposer.swift`; Test `PageComposerTests.swift`,
`Tests/FeedDomainTests/LookFixtures/stories.json`

**Interfaces — Produces:**

```swift
public struct PictureFacts: Hashable, Codable, Sendable {
    public static let version = 1
    public var width, height: Int
    public var textShare: Double                 // 0...1
    public var faces: [UnitRect]                 // origem no alto, à esquerda
    public var subject: UnitRect?
    public var labels: [String]                  // identificadores do Vision com confiança >= 0.3
    public var isCalmAbove, isCalmBelow, isDrawing: Bool
    public var tint: String                      // "#rrggbb"
}
public struct StoryFacts: Hashable, Sendable {
    public var id: Int64                         // originRecordID
    public var source: String, topic: String?, media: String
    public var title: String, text: String?
    public var minutes: Int?, date: Date?
    public var picture: PictureFacts?            // nil: sem foto, ou ainda sem medida
    public var pictureIsRepeated: Bool
    public var look: FeedLook                    // já preenchido: faixa sobre feed sobre app
}
public struct PageForm: Hashable, Codable, Sendable {
    public var key: String
    public var count: Int
    public var energy, height: Double            // height em telas
    public var isPictureLed: Bool
    public var custom: CustomForm?               // por extenso, quando feita de peças
}
public struct LaidPage: Hashable, Sendable { public var form: PageForm; public var stories: [Int64]; public var unmetRules: [Int] }
public struct PageRecord: Hashable, Codable, Sendable { public var form: PageForm; public var sources: [String]; public var topics: [String] }
public enum PageComposer {
    public static func compose(
        _ stories: [StoryFacts], after: [PageRecord], screensRead: Double, limit: Int, seed: UInt64, variesForLearning: Bool = false
    ) -> [LaidPage]
}
extension StoryCondition { public func accepts(_ story: StoryFacts) -> Bool }
```

`StoryFacts.pictureKind` é calculado: `none`; `repeated`; `small` (largura < 560); `poor` (< 320); `drawing`; senão `own`. `shape`: `tall` < 0,9, `wide` >
1,2, senão `square`. Valores de `shows` como em `SHOWS` do protótipo; `face` pede um rosto, `text` pede `textShare >= 0.03`.

A nota de cada página candidata segue `edit()` do protótipo, com os mesmos pesos. Três ajustes: `prefer` soma 22 por ponto de cada traço; uma
regra só exige quando há material; com `base: cards`, a primeira história da fila está sempre na página.

- [ ] **Step 1:** Gerar `stories.json` com 374 histórias misturadas e 97 de fonte única a partir dos dados do protótipo, **sem títulos nem endereços
  reais**: título trocado por texto do mesmo tamanho, fonte por `fonte-1`, `fonte-2`.
- [ ] **Step 2:** Testes que falham:

```swift
func testNoStoryIsLostOrRepeated()            // 6 sementes, 6 visuais, 7 materiais
func testNoFormTwiceInARow()                  // salvo regra, ou fila com uma forma possível
func testTheSameInputGivesTheSamePages()
func testCardsKeepTheOrderOfArrival()         // base cards com uma regra: ordem de chegada, fora o conjunto da regra
func testTheOpeningIsStrongerThanTheMiddle()  // energia média, 4 telas contra telas 9 a 60: diferença >= 0.12
func testCalmOpensNoWeakerThanItGoesOn()      // visual "Calma": hoje falha no protótipo (0,19 contra 0,33)
func testOneSourceStillVaries()               // 26 histórias de capa única: >= 6 formas
func testASourceWithOneOrTwoStories()         // 1 e 2 histórias: todas publicadas, count da forma <= histórias
func testPicturesNotReadYetUseAGeneralForm()  // picture nil com foto: nunca plates, faces, horizon
func testPicturesWithTextAreNeverCropped()    // textShare 0.03: nenhuma forma com recorte ou título por cima
func testAPageHasOneLook()                    // faixas de visual diferente nunca dividem página
func testARuleWithoutStoriesIsReported()      // unmetRules == [0]
func testAPageTakesUnderTwoMilliseconds()     // 60 histórias, média de 100 páginas
```

- [ ] **Step 3:** PACOTE `PageComposerTests`. Esperado: não compila.
- [ ] **Step 4:** Implementar o compositor e as formas de peças, com as nove de `CASA` do protótipo e `card` como última saída. Para `Calma`, a página
  de abertura escolhe pela força pedida em `rhythm.opening`, sem o piso fixo de energia do protótipo.
- [ ] **Step 5:** Repetir. Esperado: 0 falhas. Rodar `bash scripts/verify-runtime-v2-boundaries.sh`. Commit `feat(look): stories become pages`

### Task 5: Os fatos da foto

**Files:** Create `FeedMedia/PictureReading.swift`, `FeedStorage/Publication/PictureFactsStore.swift`; Modify `Migrations/RuntimeMigrations.swift`,
`scripts/verify-runtime-v2-boundaries.sh`, `feedmine/RuntimeV2/V2MediaPipeline.swift`; Test `PictureReadingTests.swift`, `PictureFactsStoreTests.swift`

**Interfaces — Consumes:** `PictureFacts`. **Produces:**

```swift
public struct PictureReader: Sendable { public func read(_ bytes: Data) throws -> PictureFacts }
public struct PictureFactsStore: Sendable {
    public func save(_ facts: PictureFacts, digest: String) throws
    public func facts(for digests: [String]) throws -> [String: PictureFacts]   // só da versão atual
    public func repeatedPictures(among records: [OriginRecordID]) throws -> Set<OriginRecordID>
}
```

Migração `v11_picture_facts`: tabela `picture_facts(content_digest TEXT PRIMARY KEY, version INTEGER NOT NULL, facts TEXT NOT NULL)`.
Repetida: o mesmo `media_candidate.resource_url`, ou o mesmo digest, em outras duas histórias entre as 20 últimas da fonte.

- [ ] **Step 1:** Testes que falham: foto gerada no teste com texto grande dá `textShare >= 0.03`; imagem lisa dá `isCalmAbove`; imagem vazia ou bytes ruins
  lançam erro sem derrubar; `testACoverInThreeStoriesIsRepeated`, `testTwoStoriesAreNotEnough`; medidas de versão antiga não voltam; o banco migra de v10 sem perder linha.
- [ ] **Step 2:** PACOTE `PictureReadingTests|PictureFactsStoreTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. Uma leitura da imagem reduzida a 512 px serve aos pedidos `VNRecognizeTextRequest` (`.fast`), `VNDetectFaceRectanglesRequest`,
  `VNGenerateAttentionBasedSaliencyImageRequest` e `VNClassifyImageRequest`. Acrescentar `Vision` aos módulos permitidos de `FeedMedia`. No aplicativo, ler ao
  preparar a foto, uma por vez, em prioridade `.utility`, e só quando algum visual em uso compõe.
- [ ] **Step 4:** Repetir. Esperado: 0 falhas.
- [ ] **Step 5: Medir no iPhone 14 Plus**, compilado para lançamento, com 100 fotos do feed: tempo por foto, memória máxima, e a abertura com e sem leitura.
  **Portão:** mediana até 60 ms por foto e abertura não mais que 5% mais lenta. Se passar disso, tirar a classificação da primeira página
  e medir de novo. Por decisão do Wagner, nas tarefas 5, 13 e 14, otimizar, registrar os desvios e seguir mesmo fora da meta. Uma automação por vez no iPhone. Abaixo de 700 MB livres no Mac, parar e perguntar.
- [ ] **Step 6:** Commit `feat(look): the phone measures each picture once`

## Travessia — propostas da última rodada para as tarefas 6 a 14

> Substituída em 28/12/2026: as passagens foram aprovadas e entram pelas Tarefas 17 a 19, com campos na receita. Fica como registro.

Uma linha que sai de uma foto e encontra a próxima história pode convidar o leitor a descer. A passagem dura duas ou três histórias. Cada uma conserva título, fonte, toque e leitura próprios. O gesto funciona com a página parada, inclusive numa captura de tela.

- **6 e 7 · A dobra.** Experimentar uma borda compartilhada dentro de uma única página já composta. Usar a sequência escolhida e respeitar as regras da receita. Nunca puxar uma matéria para fazer par bonito. Sem vizinho, mudança de edição ou perda de uma imagem, voltar às peças independentes. Fixar a composição na publicação.
- **8 · Leitura.** A linha é decorativa e não recebe foco. Testar em 375 e 430 pt, com texto grande, VoiceOver e leitura da direita para a esquerda. Em uma coluna acessível, desfazer a junção. Não interferir na ordem nem na área de toque.
- **10 · Órbita e No fio.** Numa dupla com céu ou fundo calmo, um arco fino sai da fotografia, passa pela margem e aponta para o segundo título. Uma variante usa a própria borda como fio sob uma silhueta. Desenhar só nas áreas livres, sempre fora de rostos e texto.
- **11 · Voo e Maré.** Uma curva pontilhada termina numa faixa tipográfica oblíqua. Na alternativa mais calma, um horizonte se desdobra em linhas finas de uma só cor que se espaçam até virar margem. Destacar um número apenas se estiver literalmente no título e preservar o sentido ao lê-lo inteiro. Duração, data e contagem continuam no lugar de metadados.
- **12 · Bauhaus.** Numa série de episódios, testar uma capa e uma lista que dividem o mesmo espaço. A seleção troca a capa sem deslocar o restante da página. Os títulos ficam inteiros e cada episódio continua acionável por conta própria.
- **13 · Janela.** Quando já existir uma máscara válida, testar uma abertura circular na margem de uma imagem monocromática que revela parte da seguinte. Dispensar recorte adicional. Descartar a variante se houver texto na foto, foco coberto ou sugestão enganosa de relação entre matérias.
- **14 · Ensaio longo.** Comparar o mesmo trecho com e sem as junções. Hipótese inicial de ritmo em 60 telas — 70% tranquilas, 20% com variação e 10% com gesto forte, sem dois gestos fortes seguidos. Registrar repetição, legibilidade, saltos, memória e quadros perdidos. Esses números orientam a avaliação, sem impor cotas ao feed.

São experiências de desenho dentro das formas aprovadas. Não acrescentam seletor, campos à receita ou animação. Preservar a revista 6 como referência para a comparação.

### Task 6: A página é publicada

**Files:** Create `FeedRuntime/Session/PageLayoutStep.swift`; Modify `RuntimeFeedSessionComposer.swift` (depois de `sequencer.sequence`, antes de `prepareMedia`),
`PublicationCoordinator.swift` (`composeCard`, junto de `lane`), `PublicationRepository.swift`, `RuntimeMigrations.swift`; Test `PageLayoutStepTests.swift`,
`RuntimeFeedSessionComposerTests.swift`

**Interfaces — Consumes:** `PageComposer.compose`, `PictureFactsStore`. **Produces:**

```swift
public struct PublishedLayout: Hashable, Sendable { public let pageStart: Int; public let slot: Int; public let form: PageForm }
// PublishedCardRecord.layout: PublishedLayout?     nil: cartão de sempre
// FeedCompositionPlan.look: FeedLook               já preenchido sobre o visual do app
```

Migração `v12_published_layout`: `ALTER TABLE published_card ADD COLUMN page_start INTEGER; … page_slot INTEGER; … page_form TEXT` (JSON de `PageForm`). As
colunas ficam fora de `payload_digest`, como `lane` e `kind`.

- [ ] **Step 1:** Testes que falham:

```swift
func testCardsPublishExactlyWhatTheyDidBefore()     // look .cards: mesmos cartões, mesma ordem, layout nil
func testAPageIsNeverSplitBetweenSegments()
func testStoriesLeftOutComeBackLater()              // reach 60, limite 24: em 5 levas, nenhuma das 60 primeiras se perde
func testTheOpeningDoesNotWaitForMorePictures()     // primeira leva prepara no máximo 5 fotos
func testRhythmGoesOnAfterRelaunch()                // screensRead e as últimas 20 páginas vêm do banco
func testLaneSharesHold()                           // 100 cartões, revista: cada faixa a até 5 pontos da parte pedida
func testABadPageFormOpensAsCards()                 // page_form ilegível: layout nil, o feed abre
```

- [ ] **Step 2:** PACOTE `PageLayoutStepTests|RuntimeFeedSessionComposerTests`. Esperado: falha.
- [ ] **Step 3:** Implementar. Com `look.composes`, pedir ao arranjo `max(cardLimit, reach)` histórias; ler os fatos já guardados; preparar e ler o que falta
  por até 300 ms por leva, fora da abertura; compor até `cardLimit`; publicar só as histórias usadas, na ordem das páginas. O alcance não muda `CompositionLedger`: o
  que não foi publicado não é marcado como mostrado.
- [ ] **Step 4:** O `digest` do visual entra na revisão editorial: trocar de visual abre uma edição nova e a anterior fica como estava. `look.prefer` fica
  **fora** desse digest, para o aprendizado não recomeçar a página.
- [ ] **Step 5:** Rodar o pacote inteiro: `swift test --package-path Packages/FeedRuntimeV2 --disable-swift-testing`. Esperado: 0 falhas. Commit
  `feat(look): a page is published with its form`

### Task 7: Desenhar as formas de peças

**Files:** Create `feedmine/Look/PageView.swift`, `feedmine/Look/PiecesView.swift`, `feedmine/Look/FocusedImage.swift`; Modify
`feedmine/RuntimeV2/MainFeedPresentationPipeline.swift`, `feedmine/Views/FeedScreen.swift` (`FeedList`); Test `feedmineTests/PageViewTests.swift`

**Interfaces — Consumes:** `PublishedLayout`. **Produces:**

```swift
struct MainFeedPageRow: Identifiable { let id: String; let form: PageForm?; let rows: [MainFeedRow] }   // id: o da primeira história
// MainFeedSection.pages: [MainFeedPageRow]
struct PageView: View { let page: MainFeedPageRow; let actions: PageActions }   // form nil: FeedListRow de hoje
struct FocusedImage: View { let image: RenderImage; let ratio: CGFloat; let focus: UnitRect? }          // nunca corta o foco
enum LookColor { static func ink(on hex: String) -> Color }   // preto ou branco, contraste >= 4.5
```

- [ ] **Step 1:** Testes que falham: linhas seguidas de mesmo `pageStart` viram uma página; página com história removida vira cartões; `ink(on:)` dá contraste
  de pelo menos 4,5 em 200 cores; `FocusedImage` contém o rosto em 1:1, 4:5 e 16:9; cada forma de `CASA`, desenhada com `ImageRenderer` a 390 pt, tem altura
  maior que zero e nenhum título cortado; foto ausente não deixa buraco.
- [ ] **Step 2:** APP `PageViewTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. Cada história é um alvo de toque próprio de pelo menos 44 pt, com as ações do cartão de hoje (abrir, salvar, tocar, copiar, ver
  fonte) no toque longo. Áudio e vídeo tocam pelo mesmo caminho do cartão. A visibilidade é contada por história.
- [ ] **Step 4:** Repetir. Depois, `python3 scripts/release_tests.py run` com o visual em cartões. Esperado: tudo verde, igual a antes.
- [ ] **Step 5:** Ver no simulador as nove formas com fotos reais, no claro e no escuro, e comparar com a revista 6. Commit `feat(look): pages are drawn`

### Task 8: Letra grande, voz e outros alfabetos

**Files:** Modify `PageView.swift`, `PiecesView.swift`; Test `feedmineTests/PageAccessibilityTests.swift`

- [ ] **Step 1:** Testes que falham: em `.accessibility1` ou maior, toda página vira cartões em uma coluna, com as mesmas histórias e na mesma ordem; a ordem de
  leitura é título, fonte, duração; com menos movimento ligado, nada entra animado; em árabe, `side`, `zigzag` e `cascade` começam pela direita.
- [ ] **Step 2:** APP `PageAccessibilityTests`. Esperado: falha. Implementar. Repetir. Esperado: 0 falhas.
- [ ] **Step 3:** Commit `feat(look): pages work with large text, VoiceOver and right-to-left`

---

# Parte 3: a revista

Ao fim: o leitor escolhe, edita e compartilha o visual. **É a primeira versão que vale mandar ao TestFlight.**

### Task 9: O visual do app, os prontos e o convite

**Files:** Create `feedmine/Look/LookSettings.swift`, `feedmine/Look/LookEditorView.swift`, `feedmine/Look/LookInviteView.swift`; Modify
`SettingsSheetView.swift`, `CuratedFeedInspectorView.swift`, `FeedScreen.swift`, `V2FullRuntime.swift`; Test `feedmineTests/LookSettingsTests.swift`

**Interfaces — Produces:**

```swift
@MainActor @Observable final class LookSettings {
    var appLook: FeedLook
    static let ready: [(id: String, look: FeedLook)]      // magazine, cards, calm, compact, pictures
    static func first(hasSeenOnboarding: Bool, saved: FeedLook?) -> (look: FeedLook, invites: Bool)
    static func summary(of look: FeedLook) -> [LookNotice] // regras sem material, em palavras
}
```

- [ ] **Step 1:** Testes que falham:

```swift
func testANewInstallOpensAsAMagazine()        // hasSeenOnboarding false, saved nil: .magazine, sem convite
func testAnUpdateStaysWithCardsAndIsInvited() // true, nil: .cards, convite
func testTheInviteAppearsOnce()               // recusar, aceitar ou fechar: nunca mais
func testAFeedWithoutLookFollowsTheApp()      // fonte, filtro, busca e receita sem look
func testChangingTheLookKeepsWhatWasRead()    // volta a cartões: a posição anterior é a mesma história
func testAnInvalidTextIsNotSaved()            // mostra o lugar; o visual anterior continua
```

- [ ] **Step 2:** APP `LookSettingsTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar as telas. Em Ajustes e no editor de cada feed, "Aparência": os prontos com miniatura do próprio feed; seis controles, Peso da
  imagem, Histórias por tela, Ousadia, Variedade, Força da abertura, Força do meio; prévia ao vivo com as últimas 60 histórias do feed; "Editar texto" para o JSON. "Cartões"
  é sempre o segundo item, a um toque. O convite é um cartão no topo do feed, com prévia de três páginas do próprio feed e dois botões: "Experimentar revista"
  e "Ficar com cartões".
- [ ] **Step 4:** Exportar, receber e "Criar com IA" passam a levar `look`: o pedido à IA diz que a aparência pode ser descrita. Uma receita sem `look` continua sem.
- [ ] **Step 5:** Repetir os testes. Jornada nova em `scripts/release_tests.py`, suíte `journeys`: abrir como quem atualizou, aceitar o convite, rolar
  20 páginas, abrir uma história, voltar ao mesmo lugar, voltar a cartões. Commit `feat(look): readers choose and edit the look`

**Ordem da Parte 3:** 9, 17, 10, 11, 12, 18, 13, 19, 14. As Tarefas 17 a 19 foram aprovadas pelo dono do produto em 28/12/2026. A 17 vem antes de qualquer forma elaborada.

**Referência das formas novas:** `linguagem-visual/travessia.js` (Órbita, Voo, Maré, e as funções de recorte, cor e título) e `linguagem-visual/nove.js` (as nove; usa as
funções do primeiro). As páginas com fotos estão em `Artifacts/travessia/`, só no Mac do dono do produto.

### Task 17: Notícia grave

**Files:** Create `FeedDomain/Look/GraveWords.swift`; Modify `StoryFacts.swift`, `PageComposer.swift`, `PageMaterial.swift`, `FeedRuntime/Session/PageLayoutStep.swift`, `feedmine/Look/PiecesView.swift`,
`scripts/recipe_schema.py` (uma frase); Test `GraveWordsTests.swift`, `PageComposerTests.swift`

**Interfaces — Produces:**

```swift
public enum GraveWords { public static func mark(_ text: String, language: String?) -> Bool?   // nil: idioma sem lista
                         public static let languages: Set<String> }
// StoryFacts.isGrave: Bool            nil vira false; calculado do título e do resumo
// PageForm.isSober: Bool              papel, preto ou branco; foto inteira; sem inclinação, passagem, recorte ou cor viva
// CustomForm.sober() -> CustomForm    a mesma forma sem esses efeitos
```

- [ ] **Step 1:** Testes que falham:

```swift
func testGraveStoriesOnlyGetSoberForms()        // 500 páginas com sementes diferentes, 20% graves: nenhuma em forma festiva
func testAReadersOwnFormIsSoberedNotRefused()   // regra pede forma própria inclinada e colorida: vem sem os efeitos, com a história
func testAGraveStoryDoesNotJoinAFestivePage()   // página de três: a grave fica fora ou a página inteira é sóbria
func testWordsMatchWholeWordsOnly()             // "guerra" sim, "guerrilha do marketing" não; maiúsculas e acentos não importam
func testEveryLanguageOfTheAppHasAListOrSaysNo()
func testNothingIsLostOrReordered()             // mesmas histórias com e sem a marca
```

- [ ] **Step 2:** PACOTE `GraveWordsTests|PageComposerTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. Listas curtas por idioma, com formas flexionadas e palavras inteiras; em chinês, japonês e tailandês, por trecho. Uma palavra ambígua entra: errar para o sóbrio é barato.
- [ ] **Step 4:** Repetir. Conferir os 374 títulos do protótipo, só no Mac: marcados, enganos e, lendo todos, os que escaparam. **Portão:** no máximo 1 em 10 graves escapa em português e inglês, e
  no máximo 3% dos outros são marcados. Títulos reais não entram no repositório.
- [ ] **Step 5:** Commit `feat(look): grave news is never dressed up`

### Task 10: Formas elaboradas, foto conduz

**Files:** Create `Look/HouseForms.swift`, `feedmine/Look/Forms/PictureForms.swift`; Test `HouseFormsTests.swift`, `feedmineTests/HouseFormDrawingTests.swift`

**Formas:** `full-page`, `full-photo`, `framed-photo`, `cinema`, `tall-poster`, `tall-column`, `close-up`, `magnifier`, `bite`, `stamp`, `horizon`, `diptych`, `photo-essay`.

Material, energia e altura vêm de `F`, `pick`, `en` e `he` do protótipo; o desenho, de `h`.

- [ ] **Step 1:** Teste do pacote, por forma: com o material certo, `pick` devolve `count` histórias; sem ele, `nil`; com `textShare >= 0.03`, `nil` nas que cortam. Teste do
  aplicativo, por forma: desenha a 375 e 430 pt, com título de 20 e de 160 letras, nos temas claro e escuro, sem título cortado e com contraste de 4,5.
- [ ] **Step 2:** Rodar, ver falhar, implementar, rodar. Esperado: 0 falhas.
- [ ] **Step 3:** Gravar uma imagem por forma em `.build/look/` e comparar com a revista 6, uma a uma. Diferença de composição se corrige; de fonte tipográfica, não.
- [ ] **Step 4:** Commit `feat(look): picture-led forms`

### Task 11: Formas elaboradas, letra conduz

**Files:** Create `feedmine/Look/Forms/TypeForms.swift`; Modify `HouseForms.swift` e os testes da Tarefa 10

**Formas:** `headline`, `front-page`, `first-lines`, `questions`, `fading-titles`, `poem`, `notes`, `ledger`, `title-and-thumb`, `series`, `voice`, `band`, `episode-cover`, `fallback`.

`headline`, `series` e `ledger` levam o desenho aprovado em 28/12/2026: Capitular, Oficina e Calendário. `headline`, `questions`, `fading-titles` e `poem` usam só títulos. As que mostram começo de texto (no protótipo, `EX`) usam o resumo da história; com menos
de 120 letras de resumo, a forma não é candidata. Vale também para `text-around` e as demais formas com `EX` das outras tarefas.

- [ ] **Step 1–4:** Os quatro passos da Tarefa 10, com estas formas. Commit `feat(look): type-led forms`

### Task 12: Formas elaboradas, conjuntos

**Files:** Create `feedmine/Look/Forms/SetForms.swift`; Modify `HouseForms.swift` e os testes da Tarefa 10

**Formas:** `plates`, `shelf`, `records`, `film-strip`, `portraits`, `slanted`, `postcards`, `field-notes`, `bench`, `gallery-wall`, `album`, `comic`, `level-select`,
`frames`, `stairs`, `cover-mosaic`, `three-covers`, `small-pair`.

`plates`, `postcards`, `records`, `film-strip` e `cover-mosaic` levam o desenho aprovado em 28/12/2026: Prato duplo, Correio, Lado B, Sessão dupla e Veneziana. `plates` pede comida reconhecida em todas as fotos, venha da fonte que vier. `portraits` pede um rosto só em cada.

- [ ] **Step 1–4:** Os quatro passos da Tarefa 10, com estas formas. Commit `feat(look): forms for sets`

### Task 18: Passagens, recortes de foto e pares de cor

**Files:** Create `feedmine/Look/Joins.swift`; Modify `FeedLook.swift`, `LookReader.swift`, `FormName.swift`, `PageForm.swift`, `PageComposer.swift`, `StoryFacts.swift`, `FeedMedia/PictureReading.swift`, `PiecesView.swift`, `FocusedImage.swift`, `scripts/recipe_schema.py`,
`scripts/recipe_check.py`; Test `LookReaderTests.swift`, `PageComposerTests.swift`, `scripts/test_recipe_schema.py`, `feedmineTests/JoinDrawingTests.swift`

**Interfaces — Produces:**

```swift
public enum Join: String, Codable, Sendable, CaseIterable { case none, wave, scallop, diagonal, torn, fold, band, thread }
// CustomForm.join: Join?     PictureStyle.Shape += arch, pill     background += "pair"
// FormName: orbit, flight, tide, skylight, counterpoint, on-a-wire, herbarium, seam, turned-page, crossroads, staff, spool
struct JoinView: View { let join: Join; let above: Color; let below: Color; let seed: UInt64 }   // mesma semente, mesmo desenho
enum PairColors { static func of(tint: String) -> (pale: Color, deep: Color, mid: Color, ink: Color) }   // PictureFacts.tint
// PictureFacts.flatShare: Double?    parte da foto numa cor só; sobe PictureFacts.version
```

- [ ] **Step 1:** Testes que falham: cada valor novo é lido, escrito e conferido; valor errado diz lugar e opções; `join` com `count: 1` é erro com lugar; `arch`, `pill` e `circle` nunca recebem foto com
  texto; `ink` sobre `pale` tem 4,5 em 360 matizes; foto cinza dá papel e laranja; foto com `flatShare` acima de 0,3 ou reconhecida como documento, placa ou captura de tela não abre página; duas páginas com a mesma passagem têm pelo menos 6 páginas entre elas quando há outra opção;
  cada passagem é desenhada a 375 e 430 pt, em claro, escuro e da direita para a esquerda, sem cobrir título; não recebe toque nem foco do VoiceOver.
- [ ] **Step 2:** O pedido à IA tem limite de 64.000 bytes e sobram cerca de 50. Encurtar descrições do schema antes de acrescentar as novas. O limite não muda e nenhuma regra de sentido se perde.
- [ ] **Step 3:** Implementar. Um nome lido e ainda sem desenho segue a regra de hoje: válido, nunca candidato, regra sem material.
- [ ] **Step 4:** PACOTE e APP das classes acima, `python3 -m unittest discover -s scripts`. Esperado: 0 falhas. Commit `feat(look): one story leads into the next`

### Task 13: Formas que recortam o assunto

**Files:** Create `FeedMedia/SubjectMask.swift`, `feedmine/Look/Forms/CutoutForms.swift`; Modify `HouseForms.swift` e os testes da Tarefa 10

**Formas:** `title-behind`, `text-around`, `melting-photo`, `object`.

**Interfaces — Produces:** `SubjectMask.make(from: Data) async throws -> CGImage?`, com `VNGenerateForegroundInstanceMaskRequest`; `nil` quando o assunto ocupa menos de
10% ou mais de 80% da foto. A máscara é feita antes de publicar e guardada junto da foto; sem ela, a forma não é candidata.

- [ ] **Step 1–4:** Os quatro passos da Tarefa 10, com estas formas, e mais um teste: máscara ausente nunca publica estas formas.
- [ ] **Step 5:** Medir no iPhone 14 Plus. **Portão:** até 150 ms por máscara, no máximo uma por leva. O Vision não faz recorte de assunto no simulador:
  ali o teste usa uma máscara gravada.
- [ ] **Step 6:** Commit `feat(look): forms that cut out the subject`

### Task 19: As doze formas de passagem

**Files:** Create `feedmine/Look/Forms/JoinedForms.swift`, `feedmine/Look/Forms/EpisodeForms.swift`; Modify `HouseForms.swift`, `PageForm.swift` (`drawn`) e os testes da Tarefa 10

**Formas:** `skylight`, `counterpoint`, `on-a-wire`, `herbarium`, `seam`, `turned-page`, `crossroads`; `staff`, `spool`; `orbit`, `flight`, `tide`, com as variações Penumbra, Gravura e Isóbaras.

Material e desenho vêm das duas referências; as regras, da seção "Passagens entre histórias" do desenho. `orbit`, `flight` e `tide` usam a máscara da Tarefa 13: no máximo uma por leva; sem ela, não são candidatas.
`staff` e `spool` pedem três ou mais episódios da mesma fonte, com duração. Energia: `herbarium`, `turned-page`, `staff` e `spool` até 0,55; as outras de 0,7 a 0,9.

- [ ] **Step 1–4:** Os quatro passos da Tarefa 10, com estas formas, e mais estes testes: história grave nunca entra em nenhuma; em 200 sorteios de 40 histórias de teste, cada forma não episódica é possível em
  pelo menos 90% (`tide`: 40%); nenhuma palavra é partida; `seam` recusa foto com texto; `flight` e `seam` não ficam a menos de 12 páginas uma da outra.
- [ ] **Step 5:** Rolar 60 páginas com histórias variadas e olhar todas. Mais de duas passagens a cada dez páginas é demais: ajustar o peso. Commit `feat(look): twelve forms that lead the eye down`

### Task 14: A prova da revista

- [ ] **Step 1:** No iPhone 14 Plus, compilado para lançamento, cartões contra revista: abertura fria, rolagem de 60 telas, memória. **Portão:** abertura não mais
  que 5% mais lenta; quadros perdidos não mais que hoje.
- [ ] **Step 2:** Uma fonte só de cada tipo (vídeo, podcast de capa única, fotos, texto), feed misturado, filtro só de podcasts, sem rede. Olhar 20 páginas de cada, com capturas.
- [ ] **Step 3:** Dez pedidos visuais em palavras a IAs que só leram o schema. Conferir com `recipe_check.py`. Esperado: válidas em até duas tentativas.
- [ ] **Step 4:** `scripts/release_tests.py run`. Esperado: verde. Revisão geral do ramo. Entregar ao dono do produto para ver no aparelho antes do TestFlight.

---

# Parte 4: aprender com a forma

Só começa depois de a Parte 3 estar em uso. Sem exibições reais não há o que ajustar.

### Task 15: Contar o que foi visto e lido em cada forma

**Files:** Create `feedmine/Look/LookLearning.swift`; Modify `feedmine/Recipes/RecipeLearning.swift` (`OpenHistory`), `MainFeedRuntime.swift` (`cardBecameVisible`), `FeedStore.swift`
(`learnCuratedPreference`); Test `feedmineTests/LookLearningTests.swift`

**Interfaces — Produces:**

```swift
struct LookTally: Codable, Hashable, Sendable {
    struct Cell: Codable, Hashable, Sendable { var shown = 0; var opened = 0; var read = 0 }
    var cells: [String: Cell]                    // "tema|formato|foto|área|traço:valor"
    mutating func shown(_ story: StoryFacts, in form: PageForm, area: Double)
    mutating func closed(_ story: StoryFacts, in form: PageForm, area: Double, after seconds: Double)   // >= 10: lida
}
extension PageForm { var traits: Set<String> }   // um valor de lead, size, company e tone
// OpenHistory.look: LookTally
```

Área em três faixas: até 0,2 de tela, até 0,5, acima.

- [ ] **Step 1:** Testes que falham: a mesma história na mesma edição conta uma exibição; 9 s não é leitura e 10 s é; com a opção desligada, ou sem receita, nada se
  conta; `OpenHistory` gravado por versão anterior abre; nada disso aparece na receita exportada.
- [ ] **Step 2:** APP `LookLearningTests`. Ver falhar, implementar, repetir. Esperado: 0 falhas.
- [ ] **Step 3:** Commit `feat(look): what was seen and read in each form is counted on the phone`

### Task 16: Ajustar os traços

**Interfaces — Consumes:** `LookTally`. **Produces:** `LookLearning.adjusted(_ look: FeedLook, by tally: LookTally) -> FeedLook`

Regra, para cada traço (dois valores opostos): comparar leituras por exibição dentro da mesma célula de tema, formato, foto e área; juntar as células pela
razão de chances de Mantel-Haenszel; mexer só com 400 exibições de cada lado e intervalo de 95% que não inclua 1. O passo é 0,25, uma vez por dia, dentro de -3 a 3.
`size` compara leituras por abertura, porque tamanho muda sozinho a chance do toque.

- [ ] **Step 1:** Testes que falham:

```swift
func testAThousandReadersWithoutTasteDoNotDrift()   // simulados, sem preferência: |ajuste| médio < 0.1, até 5% passam de 0.25
func testARealTasteIsFound()                        // leitura 5% contra 10%: o traço certo sobe em 9 de cada 10 simulados
func testBigPicturesDoNotWinForBeingBig()           // toque proporcional à área, sem gosto: size e lead ficam em 0
func testAHandSetNumberIsKeptAndMovedFrom()         // valor à mão é o ponto de partida
func testNothingMovesUnder400()
func testLearningNeverRestartsThePage()             // mesmo digest de edição antes e depois
```

- [ ] **Step 2:** Ver falhar, implementar, repetir. Esperado: 0 falhas.
- [ ] **Step 3:** Ligar `variesForLearning` quando a opção está ligada: uma página em dez, escolhida pela semente, usa a segunda melhor forma. Nunca contra `rules`, `never` ou
  `base: cards`. Teste em `PageComposerTests`: de 8% a 12% das páginas, em 1.000.
- [ ] **Step 4:** O peso que uma abertura dá ao **assunto** em `RecipeLearning.opened` é multiplicado por 1,5 em área pequena, 1 em média e 0,67 em grande. Teste: a mesma
  história aberta em lista move mais que em página inteira.
- [ ] **Step 5:** No editor, sob os controles: "Ajusta com o que você lê", ligado ou desligado, e os traços com o número atual, editáveis. Receita recebida começa desligada.
- [ ] **Step 6:** Pacote, aplicativo e `release_tests.py run`. Esperado: verde. Commit `feat(look): the look follows what is read`

## Fica para depois

- iPad com mais colunas.
- `sets.by` (juntar por série, mês ou duração), toque para ampliar a foto, capítulos de vídeo na horizontal.
