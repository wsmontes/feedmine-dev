# Receita aberta, etapas 1 e 2: plano de construção

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** O leitor exporta, importa, cria com sua IA e mistura feeds descritos por um arquivo JSON aberto, e o feed segue as proporções escritas nele.

**Architecture:** A receita, sua leitura e suas regras ficam em `FeedDomain/Recipe`, em Swift puro, testadas sem simulador. O motor ganha um caminho próprio para receitas (`RecipeRotation`) ao lado do atual, que continua servindo a abertura e os presets sem mudança. O app converte os feeds de hoje, entrega ao motor a receita já compilada contra o catálogo e desenha as telas.

**Tech Stack:** Swift 6, SwiftUI (iOS 18), GRDB, pacote FeedRuntimeV2, XCTest, Python 3 só com a biblioteca padrão.

**Spec:** `docs/superpowers/specs/2026-12-25-receita-aberta-design.md`

## Global Constraints

- Decisão do dono do produto em 26/12/2026: trabalhar direto na branch `feat/1.0.1`, sem worktree, até um novo TestFlight. O schema só vai para o site com o sim dele.
- `format` é `feedmine.recipe`, `version` é `1`, a extensão é `.feedmine`; `.json` também entra.
- Limites: 1 MB, 50 faixas, 500 endereços, 200 palavras por lista, 5 níveis de condição.
- O arquivo leva só parâmetros. Nunca histórico, justificativa, nem se um valor foi aprendido.
- Campo desconhecido ou versão mais nova: a receita não entra, e a mensagem diz onde.
- Importar nunca substitui um feed nem o ativa sem toque. Só http e https.
- `prefer` nunca remove nada e nunca muda um `share`.
- Em 100 cards com conteúdo suficiente, cada faixa fica a até 5 pontos do seu `share`.
- A abertura do feed não fica mais lenta no iPhone 14 Plus.
- `FeedDomain` importa só Foundation; `scripts/verify-runtime-v2-boundaries.sh` tem de passar.
- Nunca rodar `xcodegen`: arquivos novos do app e dos testes entram à mão em `feedmine.xcodeproj/project.pbxproj`.
- Textos de tela com `String(localized:)`. Simulador: só o `FeedMine Bench`.

## Review Focus

1. Resposta colada com conversa em volta, dois blocos JSON ou aspas curvas: o app acha a receita e a lê (Tarefa 11).
2. A mesma receita importada duas vezes: nasce um segundo feed, com " 2" no nome, e o primeiro não muda (Tarefa 6).
3. Faixa com uma só fonte e `share` acima de 50: a fonte não se repete em seguida, e as outras faixas completam (Tarefa 7).
4. Um feed antigo ilegível no banco do leitor: a conversão o deixa como está e o app abre (Tarefa 6).
5. Receita recebida sem internet: a prévia mostra as contagens de fontes, diz que ainda não há matérias guardadas e deixa salvar (Tarefa 11).

## Decisões deste plano

Medidas e simuladas em 25/12/2026; os scripts estão em `docs/superpowers/plans/receita-aberta/`.

- **Quem é a próxima faixa:** crédito. A cada card, toda faixa com matéria ganha `share / soma dos shares das que têm`, até o teto de 1; sai a de maior crédito, que paga 1. Em 3.005 combinações de 2 a 12 faixas, com o app reaberto a cada página, o pior desvio em 100 cards foi de 1,5 ponto. Uma faixa vazia por 100 cards voltou sem disparar em sequência.
- **Força de `prefer`:** a chance de uma fonte é proporcional a `exp(β · soma dos pesos)`, com `β = 5 · (1 − discovery) + 0,2`. Comparado com o Composer de hoje em seis casos (en e pt), 5 foi o melhor valor testado, com diferença média de 13 pontos. **A equivalência é aproximada**, não exata.
- **Tema:** vem do catálogo, não mais das palavras. Alguns feeds atuais vão trocar parte das fontes por isso.
- **Tema extinto:** ao importar, tema desconhecido é erro, porque quase sempre é engano da IA. Em receita já salva, vira faixa vazia com nome.
- **`prefer` com tema inexistente:** a receita entra, e a prévia avisa. O schema não consegue recusar sem crescer muito.
- **Smart Feeds de hoje:** exportam. Um Smart Feed importado vira uma receita de uma faixa no motor novo.

## Arquivos

| Arquivo | Responsabilidade |
|---|---|
| `scripts/recipe_schema.py`, `scripts/recipe_check.py` | gerar o schema do catálogo; conferi-lo |
| `feedmine/Resources/recipe-1.schema.json` | o schema, também fonte do vocabulário do app |
| `FeedDomain/Recipe/FeedRecipe.swift` | o documento |
| `FeedDomain/Recipe/RecipeReader.swift`, `RecipeWriter.swift` | ler com erros localizados; escrever sempre igual |
| `FeedDomain/Recipe/RecipeVocabulary.swift` | valores permitidos, lidos do schema |
| `FeedDomain/Recipe/RecipeWords.swift` | comparação por palavra inteira |
| `FeedDomain/Recipe/CompiledRecipe.swift` | receita + catálogo → a faixa de cada matéria |
| `FeedDomain/Recipe/RecipeCombining.swift` | misturar |
| `FeedRuntime/Selection/RecipeTurns.swift`, `RecipeRotation.swift` | proporção e ordem |
| `feedmine/Recipes/RecipeConversion.swift`, `RecipeLearning.swift` | feeds de hoje → receita; ajuste pelo que se abre |
| `feedmine/Recipes/RecipeInbox.swift`, `RecipeRequest.swift` | achar a receita em um texto; o pedido à IA |
| `feedmine/Views/Recipes/*.swift` | prévia, criar com IA, misturar |

`FeedDomain/…` e `FeedRuntime/…` ficam em `Packages/FeedRuntimeV2/Sources/`.

Testes do pacote: `swift test --package-path Packages/FeedRuntimeV2 --disable-swift-testing --filter <Classe>`.
Testes do app: `xcodebuild test -project feedmine.xcodeproj -scheme feedmine -destination 'platform=iOS Simulator,name=FeedMine Bench' -derivedDataPath .build/jump-dd COMPILER_INDEX_STORE_ENABLE=NO -only-testing:feedmineTests/<Classe>`.

---

# Etapa 1: o arquivo

### Task 1: O schema no repositório

**Files:**
- Create: `scripts/recipe_schema.py`, `scripts/recipe_check.py`, `scripts/test_recipe_schema.py`
- Create: `feedmine/Resources/recipe-1.schema.json` (no projeto Xcode, como recurso)
- Create: `Packages/FeedRuntimeV2/Tests/FeedDomainTests/RecipeFixtures/{valid,refused}/*.json`
- Create: a spec e este plano em `docs/superpowers/`, e `turns.py`, `turns2.py`, `today.py` em `docs/superpowers/plans/receita-aberta/`

**Interfaces:**
- Produces: `python3 scripts/recipe_schema.py` escreve o schema; com `--check` sai com 1 se o arquivo não corresponde ao catálogo. `recipe_check.problems(recipe: dict) -> list[str]`.

Os originais estão em `.build/receita-aberta/`: `make_schema.py`, `check_schema.py` e as respostas do teste com IA (`t1`, `t2`, `t3`).

- [ ] **Step 1:** Levar as 23 receitas das respostas para `valid/`, com as 4 do schema. Escrever em `refused/` as 12 de `check_schema.py`, mais `version: 2`, 51 faixas, 501 endereços e condição com 6 níveis. Cada recusada é `{"at": "<caminho>", "recipe": {…}}`.
- [ ] **Step 2: Teste que falha** em `scripts/test_recipe_schema.py` (unittest, como os vizinhos):

```python
def test_every_valid_fixture_is_accepted(self): self.assertEqual(problems(recipe), [])
def test_every_refused_fixture_is_refused_where_it_says(self): self.assertTrue(any(p.startswith(at) for p in problems(recipe)))
def test_schema_matches_the_catalogue(self): self.assertEqual(run("scripts/recipe_schema.py", "--check").returncode, 0)
def test_compact_schema_fits_a_chat(self): self.assertLess(len(compact), 60_000)
```

- [ ] **Step 3:** Rodar `python3 -m unittest scripts.test_recipe_schema`. Esperado: FAIL, módulo inexistente.
- [ ] **Step 4:** Trazer os dois scripts com caminhos relativos ao repositório. JSON Schema não limita a profundidade nem a soma de endereços: `recipe_check.py` confere esses dois à parte. Caminhos no formato `lanes[2].from.topic[0]`.
- [ ] **Step 5:** Rodar de novo. Esperado: OK. Commit `feat(recipe): the open recipe's schema, made from the catalogue`.

### Task 2: Ler e escrever uma receita

**Files:**
- Create: `FeedRecipe.swift`, `RecipeReader.swift`, `RecipeWriter.swift`, `RecipeVocabulary.swift`
- Modify: `Packages/FeedRuntimeV2/Package.swift` (`resources: [.copy("RecipeFixtures")]` em `FeedDomainTests`)
- Test: `Packages/FeedRuntimeV2/Tests/FeedDomainTests/FeedRecipeTests.swift`

**Interfaces:**
- Produces:

```swift
public struct FeedRecipe: Hashable, Sendable {
    public var name: String
    public var languages: [String]            // vazio: todos
    public var lanes: [Lane]
    public var prefer: [String: Double]
    public var discovery: Double?             // nil: 0,5
    public var exclude: Exclusion
    public struct Lane: Hashable, Sendable {
        public var name: String, share: Double, from: Condition
        public var languages: [String], exclude: Exclusion, prefer: [String: Double], discovery: Double?
    }
    public struct Exclusion: Hashable, Sendable { public var matching: Condition?; public var words: [String] }
    public struct Condition: Hashable, Sendable {
        public var names, topic, tags, region, language, media, nature, activity, sources, about: [String]
        public var minQuality: Int?, maxAgeHours: Int?
        public var all: [Condition], any: [Condition]
        public var not: Condition?            // guardado em uma caixa: uma struct não contém a si mesma
    }
    public var text: String { get }           // JSON canônico
    public var digest: String { get }         // 16 hex do texto canônico sem o nome
}
public struct RecipeProblem: Error, Hashable, Sendable { public let path: String; public let message: String }
public struct RecipeProblems: Error, Sendable { public let all: [RecipeProblem]; public var text: String { get } }
public struct RecipeVocabulary: Sendable { public init(schema: Data) throws }
public enum RecipeReader {
    public static func read(_ data: Data, vocabulary: RecipeVocabulary, isStored: Bool = false) throws -> FeedRecipe
}
```

- [ ] **Step 1: Testes que falham:**

```swift
func testAcceptsWhatTheSchemaAccepts()      // cada fixture de valid/ é lida
func testRefusesWhatTheSchemaRefuses()      // cada uma de refused/ falha, com um problema cujo path começa por "at"
func testWritingAndReadingGivesTheSameText() // read(r.text).text == r.text, para toda valid/
func testKeysComeInTheOrderOfTheManual()    // format, version, name, languages, lanes, prefer, discovery, exclude
func testAZeroWeightIsNoWeight()            // {"media:video": 0} e {} dão o mesmo text
func testTheNameIsNotTheAlgorithm()         // dois nomes, mesmo digest
func testTellsEveryProblemAtOnce()          // tema errado e share 0: dois problemas
func testANewerVersionSaysSo()              // path == "version"
func testAStoredRecipeKeepsATopicThatIsGone() // isStored: true lê; false recusa
func testRefusesMoreThanOneMegabyte()       // path == "" , sem interpretar o JSON
```

- [ ] **Step 2:** Rodar `--filter FeedRecipeTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. O leitor parte de `JSONSerialization` e percorre a árvore à mão, porque `Codable` ignora campos desconhecidos e para no primeiro erro. O vocabulário sai dos `const` de `$defs/{topic,region,language,media,nature,activity}`, para não existir uma segunda lista. O escritor é próprio: recuo de 2, `prefer` em ordem alfabética, números sem zeros à direita, campos vazios omitidos.
- [ ] **Step 4:** Rodar os testes e `bash scripts/verify-runtime-v2-boundaries.sh`. Esperado: PASS. Commit `feat(recipe): read and write the open recipe`.

### Task 3: O tema que o catálogo dá à fonte

**Files:**
- Modify: `feedmine/Models/FeedSource.swift` (campo, `init`, `CodingKeys`, `SourceReference`), `feedmine/Services/OPMLParser.swift:727-750`, `feedmine/Services/CuratedPreferenceEngine.swift:362`
- Test: `feedmineTests/CuratedPreferenceEngineTests.swift`

**Interfaces:**
- Produces: `FeedSource.topic: String?`, no formato do schema (`technology-science/space-astronomy`, ou só `sports`). `OPMLParser.topicSlug(_ topic: String?, _ subtopic: String?) -> String?`.

- [ ] **Step 1: Testes que falham:**

```swift
func testTopicIsWrittenAsInTheSchema() {
    XCTAssertEqual(OPMLParser.topicSlug("Technology & Science", "Space & Astronomy"), "technology-science/space-astronomy")
    XCTAssertNil(OPMLParser.topicSlug(nil, nil))
}
func testTheCataloguesTopicWinsOverTheWords()  // topic "sports/football", título "Science Weekly" → .sports
func testASourceWithoutTopicIsStillGuessed()   // as adicionadas pelo leitor seguem como hoje
func testEveryBundledTopicIsInTheSchema()      // lê um OPML do pacote; todo topic está no RecipeVocabulary
```

- [ ] **Step 2:** Rodar `CuratedPreferenceEngineTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. Slug: minúsculas, tudo que não é `[a-z0-9]` vira um hífen, sem hífen nas pontas. Quando o tema tem um só subtema, o schema só conhece o tema: o slug que não está no vocabulário fica só com a primeira parte. `CuratedPreferenceEngine.topic(for:)` consulta `source.topic` antes das palavras.
- [ ] **Step 4:** Rodar. Esperado: PASS. Commit `feat(catalogue): the topic of a source is the one its editors gave it`.

### Task 4: A receita contra o catálogo

**Files:**
- Create: `CompiledRecipe.swift`, `RecipeWords.swift`
- Test: `Packages/FeedRuntimeV2/Tests/FeedDomainTests/CompiledRecipeTests.swift`

**Interfaces:**
- Consumes: `FeedRecipe` (Tarefa 2).
- Produces:

```swift
public struct RecipeSource: Sendable {
    public let key, title, region, media: String        // key = EditorialSourceKey.catalogIdentity
    public let topic, language, nature, activity: String?
    public let tags: [String], styles: Set<String>      // styles: reference, specialist, distinctive
    public let quality: Int?
    public let likelyLanguages: Set<String>             // só quando language é nil
}
public struct RecipeStory: Sendable {
    public let sourceKey, text: String, publishedAt, now: Date
    public let language: @Sendable () -> String?        // chamada só quando a fonte não diz o idioma
}
public struct CompiledRecipe: Sendable {
    public struct Lane: Sendable {
        public let key, name: String                    // key: nome; repetidos ganham "#2", "#3"
        public let share: Double                        // fração de 1
        public let strength: Double                     // 5 * (1 - discovery) + 0.2
        public let alternatesKinds: Bool                // falso se há peso "media:" para a faixa
        public let whole: Set<String>                   // fontes que entram sem olhar a matéria
        public let byStory: Set<String>                 // fontes cujas matérias são julgadas uma a uma
        public let dedicated: Set<String>               // de byStory ou whole, as dedicadas a um termo de about
    }
    public init(_ recipe: FeedRecipe, sources: [RecipeSource])
    public let lanes: [Lane]
    public let missingNames: [String], unknownSources: [String], unknownPreferences: [String]
    public func lane(of story: RecipeStory) -> Int?     // a primeira que aceita
    public func preference(of sourceKey: String, in lane: Int) -> Double
}
public enum RecipeWords {
    public static func normalized(_ text: String) -> String
    public static func contains(_ term: String, in normalizedText: String) -> Bool
}
```

- [ ] **Step 1: Testes que falham**, um por regra do schema:

```swift
func testATopicIncludesItsSubtopics()
func testFieldsTogetherMeanAllAndListsMeanAny()
func testNotWithTwoFieldsRefusesOnlyWhenBothMatch()
func testAStoryGoesToTheFirstLaneThatTakesIt()
func testExclusionOfTheFeedReachesEveryLane()
func testExcludedWordsAlsoDropStoriesOfNamedSources()
func testExcludedWordsAreNotLookedForInTheSourcesName()
func testALaneLanguageReplacesTheFeeds()
func testAStatedLanguageIsNotAskedOfTheStory()        // language() falha o teste se for chamada
func testANameIsFoundBeforeASeparator()               // "Aeon" acha "Aeon | a world of ideas"; "Aeon" não acha "Aeon Flux"
func testANameNotInTheCatalogueIsReported()           // missingNames == ["Só Notícia Boa"], sem erro
func testADedicatedSourcePassesWhole()                // "Chess Life" com tag chess, para about ["chess"]
func testBeingDedicatedDoesNotAnswerTheOtherAbout()   // all[about clima, about Amazônia]
func testWholeWordsOnly()                             // gol/golpe não; Japan/"Japan's" sim; AI/"A.I." não
func testScriptsWithoutSpacesMatchByText()            // "日本" em "海外から見た日本の今" sim
func testMaxAgeIsCountedFromNow()
func testWeightsOfFeedAndLaneAreAdded()               // e a soma não é cortada em 3
func testAnEmptyConditionTakesTheWholeCatalogue()
func testSharesAreFractionsOfOne()                    // 45/30/15/10 → 0,45…; 3/1 → 0,75
```

- [ ] **Step 2:** Rodar `--filter CompiledRecipeTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar. Cada condição é avaliada por fonte em três valores (não, sim, depende da matéria), com `all`, `any` e `not` da lógica de três valores; só o "depende" chega à matéria. As regras de `RecipeWords` para escritas sem espaço são as de `SearchExpression.matchesWords`. Títulos e tags só são normalizados se a receita usa `names`, `about` ou `tags`. Um separador é ` | `, ` - `, ` – `, ` — ` ou `: `.
- [ ] **Step 4:** Rodar. Esperado: PASS. Commit `feat(recipe): which lane each story belongs to`.

### Task 5: Os feeds de hoje como receitas

**Files:**
- Create: `feedmine/Recipes/RecipeConversion.swift`, `feedmine/Recipes/RecipeLearning.swift`
- Test: `feedmineTests/RecipeConversionTests.swift`

**Interfaces:**
- Consumes: `FeedRecipe`, `RecipeVocabulary`.
- Produces:

```swift
enum RecipeConversion {
    static func recipe(name: String, from profile: CuratedProfileDefinition, vocabulary: RecipeVocabulary) -> FeedRecipe
    static func recipe(from smart: SmartFeed, collection: [String], topics: [String], vocabulary: RecipeVocabulary) -> FeedRecipe
    static func profile(from recipe: FeedRecipe) -> CuratedProfileDefinition   // ponte até a Tarefa 10
}
struct OpenHistory: Codable, Sendable { var counts: [String: Int]; var evidence: [CuratedEvidence] }
enum RecipeLearning {
    static func opened(_ source: FeedSource, title: String, recipe: FeedRecipe, history: OpenHistory) -> (FeedRecipe, OpenHistory)
}
```

Regras da conversão:
- Uma faixa com o nome do feed e `share` 100. Formato com peso ≤ −3 vira `not: {media}` e sai de `prefer`.
- Peso final `p = w · (1 + 3c)`, com `c = confidence(for:)`, cortado em ±3 e arredondado em 2 casas. É o peso de hoje vezes 4, igual para todos, então a ordem das fontes não muda enquanto nenhum peso bate em ±3.
- `scope:` não existe no arquivo: `region:global += 0,5 · (p(scope:global) − p(scope:regional))`.
- Chave fora do vocabulário ou com `|p| < 0,05` é descartada; ficam no máximo as 100 maiores.
- Smart Feed: cada termo exigido vira `{"about":[termo]}` em `all`. Região, tema, idioma e formato viram os campos iguais; termos e palavras excluídos vão para `exclude.words`; coleção vira `sources`. Se só procurava em fontes, `about` dá lugar a `any: [names, tags]`.

Regra do aprendizado: ao abrir pela n-ésima vez um sinal, somar `f(n) − f(n−1)` ao número atual, com `f(n) = 0,055 · n · (1 + 3 · (1 − e^(−n/3,5)))`. Para `scope`, 0,03 e metade disso em `region:global`, negativo se a fonte é de um país. Assim uma mudança feita à mão é respeitada.

- [ ] **Step 1: Testes que falham:**

```swift
func testTheOrderOfSourcesIsTheSameAfterConversion()   // 200 fontes, pesos que não chegam a ±3: mesma ordem antes e depois
func testAFormatTurnedOffBecomesNot()
func testAWeightSaysNotWhereItCameFrom()               // perfil aprendido e escrito à mão com o mesmo p → mesmo text
func testScopeBecomesTheGlobalRegion()
func testARequiredTermIsRequired()                     // "nerd cast" → all com dois about
func testACollectionGoesAsItsAddresses()
func testEveryConvertedRecipeIsValid()                 // read(text) não falha, para 50 perfis aleatórios com semente fixa
func testOpeningAddsWhatTheOldEngineWouldGive()        // 10 aberturas: a menos de 0,01 da conversão do perfil antigo
func testAWeightChangedByHandIsKept()                  // 2,0 → a próxima abertura soma a partir de 2,0
```

- [ ] **Step 2:** Rodar `RecipeConversionTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar as três partes acima.
- [ ] **Step 4:** Rodar. Esperado: PASS. Commit `feat(recipe): today's feeds, written as recipes`.

### Task 6: Um só conjunto de parâmetros, guardado e exportado

**Files:**
- Modify: `feedmine/Services/UserStateStore.swift` (migração depois de `v12_bookmark_copies`; `CuratedFeedStore`), `feedmine/Models/CuratedFeed.swift`, `feedmine/Models/FeedRecipeDefinition.swift`, `feedmine/Services/FeedRecipeResolver.swift`
- Modify: `feedmine/Services/FeedStore.swift:4685` e `:5108-5180` e `:7300-7360`, `feedmine/Services/FeedLoader.swift`, `feedmine/Services/ExportEngine.swift:63`
- Modify: `feedmine/Views/CuratedOnboardingView.swift`, `feedmine/Views/CuratedFeedInspectorView.swift`
- Test: `feedmineTests/FeedRecipeDefinitionTests.swift`, `feedmineTests/FeedStoreTests.swift`

**Interfaces:**
- Produces:

```swift
struct CuratedFeed { let id: Int64; var recipe: FeedRecipe; var adjustsFromOpens: Bool; var history: OpenHistory
                     let createdAt, updatedAt: Date; var name: String { recipe.name } }
// CuratedFeedStore
func create(_ recipe: FeedRecipe, adjustsFromOpens: Bool, history: OpenHistory) async throws -> Int64
func update(id: Int64, recipe: FeedRecipe, adjustsFromOpens: Bool, history: OpenHistory) async throws
// FeedRecipeDefinition passa a ser só o estado da tela do Composer
init?(recipe: FeedRecipe)                              // nil com mais de uma faixa ou condição além do formato
func applying(to recipe: FeedRecipe) -> FeedRecipe     // só as chaves que a pessoa mudou
// FeedLoader
func exportedRecipe(curatedFeedID: Int64) async throws -> FeedRecipe
func exportedRecipe(smartFeedID: Int64) async throws -> FeedRecipe
```

- [ ] **Step 1: Testes que falham:**

```swift
func testMigrationConvertsEveryFeedAndKeepsTheOldColumns()
func testAFeedThatCannotBeReadDoesNotStopTheOthers()        // definition_json = "x": open_recipe fica NULL, o banco abre
func testLearningKeepsTheChoicesOfTheComposer()             // o caso em que hoje recipe_json vira NULL
func testTheHistoryIsNotInTheExportedFile()                 // o texto não contém título, contagem nem "evidence"
func testAnImportedRecipeDoesNotAdjustItself()              // adjustsFromOpens == false
func testTheSameRecipeTwiceMakesTwoFeeds()                  // "Manhã" e "Manhã 2"; o primeiro intacto
func testTheComposerDoesNotFlattenLearnedNumbers()          // 0,9 em tema não tocado continua 0,9
func testTheBackupCarriesTheReadersFeeds()                  // FeedmineBackup.recipes; backup antigo sem o campo ainda decodifica
```

- [ ] **Step 2:** Rodar as duas classes. Esperado: não compila.
- [ ] **Step 3:** Migração `v13_open_recipe`: colunas `open_recipe TEXT`, `adjusts_from_opens INTEGER NOT NULL DEFAULT 0`, `history_json TEXT` em `curated_feed`, preenchidas com a Tarefa 5. As colunas antigas ficam, sem uso, para uma volta de versão não perder feeds; linhas novas gravam `'{}'` em `definition_json`.
- [ ] **Step 4:** Trocar os usos. `presetSources()` passa a ponte `RecipeConversion.profile(from:)`, então o feed segue funcionando no motor de hoje. O Inspector edita `prefer`, `discovery` e o ajuste automático; com várias faixas, lista-as com sua porcentagem, sem editar. A versão do backup vai a 2. Menu de um feed e de um Smart Feed ganham **Exportar receita** (`ShareLink` de um arquivo `<nome>.feedmine`) e **Copiar receita**.
- [ ] **Step 5:** Rodar as duas classes, `FeedRecipeResolverTests`, `CuratedPreferenceEngineTests` e `FeedComposerPreviewTests`. Esperado: PASS. Commit `feat(recipe): a feed is its recipe, and what was opened is kept apart`.

---

# Etapa 2: o motor e as telas

### Task 7: As faixas no seu tamanho

**Files:**
- Create: `RecipeTurns.swift`, `RecipeRotation.swift` em `FeedRuntime/Selection`
- Test: `Packages/FeedRuntimeV2/Tests/FeedRuntimeTests/RecipeRotationTests.swift`

**Interfaces:**
- Consumes: `CompiledRecipe.Lane` (Tarefa 4).
- Produces:

```swift
public struct RecipeTurns: Sendable {
    public init(shares: [Double], published: [Int])     // índices de faixa dos últimos 100 cards, do mais antigo ao mais novo
    public mutating func next(stocked: Set<Int>, free: Set<Int>) -> Int?
}
struct RecipeRotation: Sendable {
    let recipe: CompiledRecipe, seed: Data
    let lastShown: [EditorialSourceKey: Int64], previousSource: EditorialSourceKey?
    let published: [Int]
    let kind: @Sendable (SupplyCandidate) -> String
    func arrange(_ choices: [SelectionChoice], lane: (SelectionChoice) -> Int?, limit: Int, at now: Date) -> [SelectionChoice]
}
```

`next`: cada faixa em `stocked` ganha `share / soma dos shares de stocked`, até 1; vence o maior crédito entre as de `free`, empate pela ordem da receita, e paga 1. `init` repete a conta sobre `published` com todas as faixas, sem deixar crédito abaixo de −1. `free` é `stocked` menos a faixa cuja única fonte acabou de falar: ela **continua ganhando crédito** enquanto espera, senão, na simulação, uma faixa de 35% cai para 29%.

Dentro da faixa vencedora:
1. Fora a fonte do card anterior, a não ser que seja a única do feed inteiro.
2. Fontes não mostradas nos últimos 100 cards; se não há, a metade que espera há mais tempo, no mínimo uma.
3. Se `alternatesKinds` e os 3 cards anteriores são do mesmo formato, outro formato quando houver.
4. Maior `strength · preferência + sorteio − 0,5 · log2(1 + dias de idade)`. O sorteio é `−ln(−ln u)`, com `u` tirado de um hash estável da semente com a chave da fonte: mesma semente, mesma página.

- [ ] **Step 1: Testes que falham:**

```swift
func testEveryLaneKeepsItsShare()               // 45/30/15/10 e 90/10, 100 cards em páginas de 24, reabrindo a cada uma: ±5
func testARandomRecipeKeepsItsShares()          // 200 receitas de 2 a 12 faixas, semente fixa: ±5
func testAnEmptyLaneGivesItsTurnsInProportion() // sem a de 15: 45/30/10 vira 53/35/12, ±5
func testALaneThatComesBackDoesNotPour()        // vazia por 100, volta: nunca 2 seguidos dela com share 15
func testOneSourceWithAThirdOfTheFeed()         // share 35, uma fonte: 35 ±5, nunca seguida de si mesma
func testOneSourceWithMostOfTheFeed()           // share 70, uma fonte: no máximo 50, nunca seguida; a página enche
func testAFeedOfOneSourceStillFills()
func testPreferenceDoesNotMoveTheShares()       // media:video -3 em tudo: proporções iguais às sem peso
func testLessVideoShowsLessVideo()              // peso -1,5, metade das fontes em vídeo: menos de 20% de vídeo
func testFullDiscoveryAlmostIgnoresPreference() // discovery 1, peso 1,5: a menos de 10 pontos do sem peso
func testNewsComesBeforeOldNews()
func testTheSameSeedGivesTheSamePage()
```

- [ ] **Step 2:** Rodar `--filter RecipeRotationTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar os dois tipos.
- [ ] **Step 4:** Rodar `RecipeRotationTests` e `FeedLaneTests` (que não muda). Esperado: PASS. Commit `feat(recipe): lanes take turns by their share`.

### Task 8: Matéria para cada faixa

Hoje a leitura para em 96 candidatas. Uma faixa pequena ou de poucas fontes ficaria sem nenhuma.

**Files:**
- Modify: `FeedRuntime/Selection/SelectionEngine.swift:46-240` e `assemble`, `FeedStorage/Selection/SelectionSupplyRepository.swift:40-150`, `FeedDomain/Plans/SelectionDraft.swift:297`
- Test: `SelectionEngineTests.swift`

**Interfaces:**
- Produces:

```swift
public struct LaneDemand: Sendable {
    public let lane: @Sendable (SupplyCandidate) -> Int?
    public let keys: [String]                  // CompiledRecipe.Lane.key, pelo índice
    public let wanted: [Int]                   // max(4, share · 96, para cima)
    public let narrow: [Int: Set<String>]      // faixas com até 400 fontes, e quais
}
// SelectionEngine.draft(..., lanes: LaneDemand? = nil, ...)
// SupplyPageRequest.sourceKeys: Set<String>? = nil
// SelectionChoice.lane: String? = nil         // a key da faixa
```

- [ ] **Step 1: Testes que falham:**

```swift
func testTheWalkGoesOnUntilTheSmallLaneHasEnough()   // 5.000 de uma faixa na frente de 4 da outra: as 4 vêm
func testANarrowLaneIsReadBySource()                 // sua matéria está além do limite da varredura: vem
func testTheReadStaysBounded()                       // faixa que não existe: no máximo as 3 janelas de hoje
func testAFullPoolDoesNotDropALane()
func testWithoutLanesNothingChanges()                // mesmo SelectionDraft de antes, campo a campo
```

- [ ] **Step 2:** Rodar `--filter SelectionEngineTests`. Esperado: não compila.
- [ ] **Step 3:** Com `lanes`, a varredura para quando toda faixa tem `wanted`, ou no limite atual; `assemble` divide o pool por `wanted`. Faixa ainda curta que está em `narrow` ganha uma leitura só das suas fontes, pelo mesmo caminho de `sourceKeyContains`, com `editorial_key IN (…)`. Candidata sem faixa não entra.
- [ ] **Step 4:** Rodar. Esperado: PASS. Commit `feat(recipe): the pool brings something for every lane`.

### Task 9: A faixa publicada é lembrada

**Files:**
- Modify: `FeedStorage/Migrations/RuntimeMigrations.swift:155`, `FeedStorage/Publication/PublicationRepository.swift:95-105,714,1117`, `FeedRuntime/Publication/PublicationCoordinator.swift:667`, `FeedRuntime/Session/RuntimeFeedSessionComposer.swift:300-353,517-535,887-904`
- Test: `RuntimeFeedSessionComposerTests.swift`, `Packages/FeedRuntimeV2/Tests/FeedStorageTests`

**Interfaces:**
- Consumes: `RecipeRotation`, `LaneDemand`, `SelectionChoice.lane`.
- Produces: `CardInsertRecord.lane: String?`; `PublicationRepository.publishedLanes(for: ContextKey, limit: Int = 100) throws -> [String]`, do mais antigo ao mais novo; e no init do compositor:

```swift
recipe: @escaping @Sendable (FeedPlan) -> (CompiledRecipe, @Sendable (SupplyCandidate) -> Int?)? = { _ in nil }
```

- [ ] **Step 1: Testes que falham:**

```swift
func testTheLaneOfEachCardIsStored()
func testTheSharesGoOnAfterARelaunch()          // compositor novo sobre o mesmo banco: 100 cards, ±5
func testCardsFromBeforeTheMigrationHaveNoLane()
func testALaneRenamedByTheReaderIsForgotten()   // nomes fora da receita não contam em `published`
func testAPageFromWhatIsStoredFollowsTheRecipe() // localPage
func testAnotherPresetComposesAsBefore()        // recipe devolve nil: SourceRotation, mesma ordem
```

- [ ] **Step 2:** Rodar `--filter RuntimeFeedSessionComposerTests`. Esperado: não compila.
- [ ] **Step 3:** Migração `v9_published_lane`: `ALTER TABLE published_card ADD COLUMN lane TEXT`. A coluna fica fora de `frozenDigest()`, que não pode mudar para cards já gravados. Quando há receita, os dois pontos que hoje usam `SourceRotation` usam `RecipeRotation`, e a reserva de vídeo não é consultada.
- [ ] **Step 4:** Rodar o pacote inteiro: `swift test --package-path Packages/FeedRuntimeV2 --disable-swift-testing`. Esperado: 0 falhas. Commit `feat(recipe): the runtime composes from a recipe`.

### Task 10: O feed do leitor corre pela receita

**Files:**
- Create: `feedmine/Recipes/RecipeCatalogue.swift`
- Modify: `feedmine/RuntimeV2/ReaderFilterRule.swift`, `MainFeedRuntime.swift:501-511,702-732`, `V2FullRuntime.swift:534-547,624,695,909`, `V2Acquisition.swift:285-335,863`, `SurfaceContextAdapters.swift:66`, `feedmine/Services/FeedStore.swift:5108,5160`
- Delete: a ponte `RecipeConversion.profile(from:)`
- Test: `feedmineTests/ReaderFilterRuntimeTests.swift`, `feedmineTests/OwnerSwapAcquisitionTests.swift`

**Interfaces:**
- Produces: `PresetSources.recipe(FeedRecipe)`; `RecipeCatalogue.compile(_ recipe: FeedRecipe, sources: [FeedSource]) async -> CompiledRecipe`; `FeedStore.activeRecipe: FeedRecipe?`.

Regras:
- **Fontes:** o catálogo inteiro, também de países desligados, como já ocorre ao escolher um tema. Nunca uma fonte que o leitor desligou.
- **Filtros do leitor** valem por cima. Ao abrir o feed, o filtro de idioma recebe a união dos idiomas das faixas, ou nenhum se uma faixa aceita todos.
- **Identidade:** `presetIdentity` é `curatedFeed:<id>|<digest>`; a chave de contexto continua sem o digest, para o leitor não perder o lugar.
- **O que se está lendo não muda:** `activeRecipe` é lida ao abrir o feed e ao salvar uma edição, nunca ao aprender. Na partida do app, uma leitura síncrona da linha ativa no `init` do `FeedStore`.
- **Busca:** a fila segue `RecipeTurns`. Em cada faixa, primeiro as dedicadas, depois as de maior preferência, depois as demais.
- **Compilar** roda fora da thread principal e é guardado em `LaunchSources`, por digest e revisão do catálogo.

- [ ] **Step 1: Testes que falham:**

```swift
func testARecipeReachesSourcesOfCountriesTurnedOff()
func testASourceTurnedOffByTheReaderStaysOut()
func testTheReadersWordFiltersStillApply()
func testAStoryOutsideEveryLaneIsNotShown()
func testEditingTheRecipeOwesANewPage()              // outra editorialRevision
func testLearningDoesNotTouchTheOpenPage()           // mesma editorialRevision até reabrir
func testRenamingTheFeedKeepsThePage()
func testDedicatedSourcesAreAskedFirst()
func testEveryLaneIsAskedAmongTheFirstSources()      // 4 faixas: as 4 nas primeiras 12 fontes
func testTheRecipeIsKnownBeforeTheFirstPlan()        // app reaberto com o feed ativo
```

- [ ] **Step 2:** Rodar as duas classes. Esperado: não compila.
- [ ] **Step 3:** Implementar. `RecipeCatalogue` monta `RecipeSource` com `editorialAssessment` para `styles` e com a regra de `ReaderFilterRule.likely` para `likelyLanguages`; o idioma da matéria é o de `FeedStore.resolvedLanguage`.
- [ ] **Step 4:** Rodar as duas classes, `MainFeedRuntimeV2Tests` e `SurfacePlanMigrationTests`. Esperado: PASS.
- [ ] **Step 5: Comparar com hoje.** Teste `testAConvertedFeedStillLeansTheSameWay`: três feeds do Composer (Tecnologia em en, Comida em en, Cultura e Natureza em pt), a parte do tema entre as fontes escolhidas por `PresetScorer.preferred` contra a de 100 cards da receita. Diferença de até 25 pontos em cada um. Passando disso, não ajustar em silêncio: levar os números ao dono do produto.
- [ ] **Step 6:** Commit `feat(recipe): the reader's feed runs on its recipe`.

### Task 11: Receber uma receita e ver antes de salvar

**Files:**
- Create: `feedmine/Recipes/RecipeInbox.swift`, `feedmine/Views/Recipes/RecipePreviewView.swift`, `feedmine/Views/Recipes/RecipeTextView.swift`
- Modify: `feedmine/feedmineApp.swift:323-372`, `feedmine/Info.plist`, `feedmine/Views/FeedScreen.swift:612`
- Test: `feedmineTests/RecipeInboxTests.swift`

**Interfaces:**
- Produces:

```swift
enum RecipeInbox { static func read(_ text: String, vocabulary: RecipeVocabulary) throws -> FeedRecipe }
struct RecipePreview: Sendable {
    struct Lane: Sendable { let name: String; let percent: Int; let sources: Int; let stories: Int; let readsStories: Bool }
    let lanes: [Lane]; let missingNames, unknownSources, unknownPreferences: [String]; let rows: [MainFeedRow]
}
func previewRecipe(_ recipe: FeedRecipe) async -> RecipePreview                       // FeedLoader
func saveRecipe(_ recipe: FeedRecipe, adding sources: [String]) async throws -> CuratedFeed
```

`read`: acha os objetos `{…}` equilibrados, respeitando textos entre aspas, e usa o primeiro que contém `feedmine.recipe`. Se ele não é JSON, tenta de novo com aspas curvas trocadas por retas. Sem nenhum, um problema: "Não há uma receita do FeedMine neste texto."

- [ ] **Step 1: Testes que falham:**

```swift
func testReadsEveryAnswerOfTheTestWithAI()        // as 23 respostas inteiras, com a conversa em volta
func testReadsTheFirstOfTwoRecipes()
func testReadsCurlyQuotes()
func testABraceInsideATextIsNotTheEnd()           // name: "Olá }"
func testSaysWhenThereIsNoRecipe()
func testTheProblemCanBePastedBack()              // o texto traz path e valores aceitos próximos
func testPreviewWithNothingStored()               // rows vazio, sources > 0
func testAnUnknownAddressNeedsAYes()              // saveRecipe sem ela em `adding`: a fonte não entra
func testSavingDoesNotOpenTheFeed()               // activePreset igual
```

- [ ] **Step 2:** Rodar `RecipeInboxTests`. Esperado: não compila.
- [ ] **Step 3:** Implementar leitura, prévia e salvamento. Fonte nova passa pelo `ImportPipeline` de hoje, com verificação.
- [ ] **Step 4: A tela.** Uma linha por faixa: porcentagem, nome, "412 fontes" ou, em `readsStories`, "23 matérias guardadas". Faixa sem fonte nem matéria aparece destacada, com "Nada encontrado para esta faixa". Abaixo: nomes não encontrados, fontes novas com um botão para cada e **Aceitar todas**, o que prefere e evita, até 3 cards. Botões **Salvar como novo feed** e **Editar**, que na etapa 2 abre o texto JSON com os erros à medida que se escreve. Depois de salvar, oferecer **Abrir agora**.
- [ ] **Step 5: As entradas.** `Info.plist`: tipo exportado `com.feedmine.recipe`, conforme `public.json`, extensão `feedmine`, com `LSHandlerRank` `Owner`; `public.json` como `Alternate`. `handleIncomingURL` aceita `.feedmine` e `.json`. Menu ao lado de "Create Curated Feed": **Abrir receita…** (arquivo) e **Colar receita** (`PasteButton`, que não dispara o aviso de colagem do iOS).
- [ ] **Step 6:** Rodar os testes; no simulador, abrir um `.feedmine` pelo app Arquivos e colar uma resposta. Commit `feat(recipe): receive a recipe and see it before saving`.

### Task 12: Criar com IA e misturar

**Files:**
- Create: `RecipeCombining.swift` (pacote), `feedmine/Recipes/RecipeRequest.swift`, `feedmine/Views/Recipes/CreateWithAIView.swift`, `feedmine/Views/Recipes/CombineRecipesView.swift`
- Test: `FeedRecipeTests.swift`, `feedmineTests/RecipeInboxTests.swift`

**Interfaces:**
- Produces:

```swift
extension FeedRecipe { public static func combining(_ parts: [(recipe: FeedRecipe, part: Double)], name: String) throws -> FeedRecipe }
enum RecipeRequest { static func text(wish: String, startingFrom recipes: [FeedRecipe], schema: String) -> String }
```

Mistura: a regra é a do schema ("HOW TO COMBINE RECIPES"). `share` de cada faixa vira `share / soma da própria receita · parte`, com 2 casas; idiomas, exclusões, pesos e `discovery` do topo descem para as faixas; sobe ao topo só o que ficou idêntico em todas. Pesos somados são cortados em ±3. As faixas entram na ordem das receitas. Mais de 50 faixas é erro com explicação.

Texto do pedido, nesta ordem: `Write a FeedMine recipe for the request below. The JSON Schema that follows is both the manual and the rule: read its descriptions before writing.`; `REQUEST:` e as palavras da pessoa; `CURRENT RECIPE:` e cada receita, se houver; `SCHEMA:` e o schema compacto.

- [ ] **Step 1: Testes que falham:**

```swift
func testSixtyAndForty()                         // 70/30 a 60% e 50/50 a 40% → 42, 18, 20, 20
func testNothingLeaksIntoTheOther()              // o exclude da Ana só nas faixas da Ana; idiomas também
func testWhatIsTheSameStaysOnTop()
func testTheOriginalsDoNotChange()
func testACombinedRecipeIsValid()                // toda dupla de valid/: read(text) não falha
func testTheRequestCarriesTheWholeSchema()
func testARecipeWithoutLanguagesStaysOpenToAll() // com outra só em pt: suas faixas não herdam pt
```

No último caso, o topo fica sem `languages`, porque só recebe o que é idêntico em todas. Assim a faixa aberta não herda nada.

- [ ] **Step 2:** Rodar. Esperado: não compila.
- [ ] **Step 3:** Implementar as duas funções.
- [ ] **Step 4: As telas.** *Criar com IA*: campo do pedido, **Começar do zero** ou **Começar deste feed**, **Copiar pedido**, **Colar resposta**, que leva à prévia; se a resposta tem erro, mostra o texto com **Copiar para a IA**. *Misturar*: escolher de 2 a 5 feeds, um controle de parte para cada, e a prévia.
- [ ] **Step 5:** Rodar os testes; percorrer as duas telas no simulador com VoiceOver e com o maior tamanho de texto. Commit `feat(recipe): make a feed with any AI, and mix two`.

### Task 13: A prova final

**Files:**
- Create: `feedmineUITests/Usability/RecipeJourneyTests.swift`
- Modify: `feedmine/Resources/Localizable.xcstrings`, `website/feedmine.app/schema/recipe-1.json` (preparado, não publicado)

- [ ] **Step 1: Jornada:** colar `Manhã sem barulho`, ver as quatro faixas, salvar, abrir, rolar 100 cards, exportar. O texto exportado é igual ao importado.
- [ ] **Step 2: A abertura atual como receita.** Escrever a mistura do High Quality em JSON e comparar as proporções em 300 cards. Registrar no plano o que o formato não consegue dizer. É medição: não troca a abertura.
- [ ] **Step 3: Tempo no iPhone 14 Plus,** com o método da rodada de desempenho de 24/12: abertura fria com High Quality e com uma receita de 6 faixas, 5 vezes cada, antes e depois. A mediana com High Quality não piora; a da receita não passa da de hoje para um feed do Composer.
- [ ] **Step 4: Textos novos** traduzidos para os idiomas do app, pelo processo atual.
- [ ] **Step 5: Três IAs de verdade.** O dono do produto cola o pedido em três IAs de empresas diferentes, dez pedidos ao todo. Conta como certo: válida em até duas tentativas e, na leitura de uma pessoa, faz o que foi pedido. Anotar se o schema coube na versão gratuita. O que falhar volta à Tarefa 1.
- [ ] **Step 6:** `scripts/release_tests.py run`. Esperado: `package`, `app` e `journeys` OK.
- [ ] **Step 7:** Com o sim do dono do produto: publicar `feedmine.app/schema/recipe-1.json`. Depois dos testes, enviar um novo build ao TestFlight.

## Fica para depois

Editar faixas com controles, copiar só uma faixa ou só as preferências, presets do app como receitas, Smart Feeds atuais no motor novo (etapa 3); galeria e atalhos do Claude e do ChatGPT (etapa 4). "Pedir à IA" já aceita duas receitas no mesmo pedido.
