import Foundation
/// Words that say a story is grave: death, war, violence, disaster or disease. A grave story is never dressed up.
public enum GraveWords {
    /// The languages with a list, by their base code. A language not here is not marked.
    public static let languages: Set<String> = Set(lists.keys)
    /// Languages written without spaces between words: a word matches anywhere in the text.
    private static let joined: Set<String> = ["zh-Hans", "zh-Hant", "ja", "th"]

    public static func mark(_ text: String, language: String?) -> Bool? {
        guard let language = normalized(language), let words = foldedLists[language] else { return nil }
        guard !text.isEmpty, !words.isEmpty else { return false }
        let folded = fold(text, language: language)
        if joined.contains(language) {
            return words.contains { word in !word.isEmpty && folded.contains(word) }
        }
        return words.contains { word in !word.isEmpty && containsWhole(folded, word) }
    }

    /// The lists folded once, with the same accent rule each language uses for the text.
    private static let foldedLists: [String: [String]] = Dictionary(uniqueKeysWithValues: lists.map {
        language, words in (language, words.filter { !$0.isEmpty }.map { fold($0, language: language) })
    })

    /// The base code with a list, or nil when that language is not marked.
    static func normalized(_ language: String?) -> String? {
        guard let code = language?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
            return nil
        }
        if code.hasPrefix("zh-hant") || code.hasPrefix("zh-tw") || code.hasPrefix("zh-hk") { return "zh-Hant" }
        if code.hasPrefix("zh") { return "zh-Hans" }
        let base = code.split(separator: "-").first.map(String.init) ?? code
        let canonical: String
        switch base {
        case "in": canonical = "id"
        case "no", "nn": canonical = "nb"
        case "iw": canonical = "he"
        case "ji": canonical = "yi"
        case "mo": canonical = "ro"
        case "tl": canonical = "fil"
        default: canonical = base
        }
        return lists[canonical] == nil ? nil : canonical
    }

    private static func fold(_ text: String, language: String) -> String {
        // Turkish and Vietnamese accents change the word: oldu is not öldü; từ từ is not tự tử.
        let keepAccents = language == "tr" || language == "vi"
        let options: String.CompareOptions = keepAccents ? [.caseInsensitive] : [.caseInsensitive, .diacriticInsensitive]
        return text.folding(options: options, locale: Locale(identifier: "en_US_POSIX")).lowercased()
    }

    private static func containsWhole(_ text: String, _ word: String) -> Bool {
        var search = text.startIndex
        while let range = text.range(of: word, range: search..<text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            if !(before.map(isWordCharacter) ?? false), !(after.map(isWordCharacter) ?? false) { return true }
            search = range.upperBound
        }
        return false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static let lists: [String: [String]] = [
        "ar": [
            "توفي", "مات", "ماتت", "موت", "وفاة", "قتيل", "قتلى", "مقتل", "قتل", "قتلت", "اغتيال", "حرب",
            "هجوم مسلح", "هجوم إرهابي", "تفجير", "انفجار", "قصف جوي", "إطلاق نار", "جرحى", "جريح", "مصاب",
            "إصابة خطيرة", "ضحايا", "كارثة", "زلزال", "سيول جارفة", "تسونامي", "حادث مميت", "تحطم طائرة",
            "انهيار مبنى", "مصرع", "مرض السرطان", "وباء", "جائحة", "أزمة قلبية", "اختطاف", "خطف", "اغتصاب",
            "إساءة معاملة", "تعذيب", "عنف أسري", "مجزرة", "يموت", "يموتون", "يقتل", "يقتلون", "هاجم", "يهاجم",
            "هوجم", "هجمات", "تسمم", "مسموم", "جريمة", "جرائم", "مأساة", "مفقود", "اختفاء", "فجر", "يفجر", "فجروا"
        ],
        "ca": [
            "mort", "morts", "morta", "mortes", "morir", "moren", "va morir", "van morir", "mortal", "ferit",
            "ferits", "ferida", "assassinat", "homicidi", "guerra", "guerres", "atemptat", "bombardeig",
            "explosió", "tiroteig", "tirotejos", "apunyalament", "apunyalat", "apunyalada", "segrest", "segrestat",
            "segrestada", "violació", "violacions", "abús", "abusos", "accident mortal", "accident greu",
            "desastre", "terratrèmol", "inundació", "inundacions", "huracà", "tsunami", "càncer", "epidèmia",
            "pandèmia", "víctima", "víctimes", "catàstrofe", "naufragi", "mor", "atac", "atacs", "ataca", "atacat",
            "enverinat", "enverinament", "crim", "crims", "tragèdia", "desaparegut", "desaparició", "bombardejat",
            "bombardeja"
        ],
        "cs": [
            "zemřel", "zemřela", "zemřeli", "zemřít", "úmrtí", "smrt", "smrti", "mrtvý", "mrtvá", "zabit",
            "zabita", "zabiti", "zabíjení", "vražda", "vraždy", "zavražděn", "zavražděna", "válka", "útok",
            "útoky", "bombardování", "nálet", "výbuch", "exploze", "střelba", "zraněný", "zraněných", "oběť",
            "oběti", "obětí", "smrtelná nehoda", "vážná nehoda", "havárie", "katastrofa", "zemětřesení", "povodeň",
            "záplavy", "rakovina", "epidemie", "pandemie", "únos", "znásilnění", "zneužívání", "napadení",
            "masakr", "umírá", "umírají", "zabíjí", "útočí", "napadl", "napaden", "otrava", "otrávený", "zločin",
            "zločiny", "tragédie", "pohřešovaný", "zmizení", "bombarduje", "bombardoval"
        ],
        "da": [
            "død", "døde", "dødelig", "dræbt", "dræbte", "dræber", "myrdet", "mord", "krig", "krige", "angreb",
            "angrebet", "bombning", "eksplosion", "eksplosioner", "skudt", "skyderi", "knivstikkeri",
            "knivstukket", "såret", "sårede", "offer", "ofre", "alvorlig ulykke", "storulykke", "katastrofe",
            "jordskælv", "oversvømmelse", "oversvømmelser", "orkan", "tsunami", "kræft", "epidemi", "pandemi",
            "vold", "voldtægt", "bortført", "kidnappet", "misbrug", "masseskyderi", "massakre", "terrorangreb",
            "selvmordsangreb", "terror", "tragedie", "togulykke", "flystyrt", "dødsulykke", "dør", "angriber",
            "bombet", "bombede", "bomber", "forgiftet", "forgiftning", "forbrydelse", "forbrydelser", "savnet",
            "forsvundet", "forsvinden"
        ],
        "de": [
            "tot", "tote", "gestorben", "starb", "starben", "tod", "tötete", "getötet", "tötet", "ermordet",
            "ermordete", "mord", "ums leben gekommen", "krieg", "angriff", "angriffe", "angegriffen", "anschläge",
            "bombenanschlag", "explosion", "schüsse", "schießerei", "erstochen", "messerangriff", "verletzt",
            "verletzte", "opfer", "tödlicher unfall", "schwerer unfall", "katastrophe", "erdbeben",
            "überschwemmung", "hurrikan", "tsunami", "flugzeugabsturz", "zugunglück", "krebs", "epidemie",
            "pandemie", "entführt", "entführung", "vergewaltigt", "vergewaltigung", "missbrauch", "massaker",
            "amoklauf", "terroranschlag", "stirbt", "greift an", "griff an", "attackiert", "vergiftet",
            "vergiftung", "verbrechen", "tragödie", "vermisst", "verschwunden", "verschwinden", "bombardiert",
            "bombte", "toter", "anschlag"
        ],
        "el": [
            "πέθανε", "πέθαναν", "θάνατος", "θάνατοι", "νεκρός", "νεκρή", "νεκροί", "σκοτώθηκε", "σκοτώθηκαν",
            "σκότωσε", "σκότωσαν", "δολοφονία", "δολοφονίες", "δολοφονήθηκε", "πόλεμος", "επίθεση", "επιθέσεις",
            "βομβαρδισμός", "βομβαρδισμοί", "έκρηξη", "εκρήξεις", "πυροβολισμοί", "πυροβολισμός", "μαχαίρωμα",
            "μαχαιρώθηκε", "τραυματίες", "τραυματίας", "τραυματίστηκε", "τραυματίστηκαν", "θύμα", "θύματα",
            "δυστύχημα", "καταστροφή", "σεισμός", "πλημμύρα", "τυφώνας", "τσουνάμι", "καρκίνος", "επιδημία",
            "πανδημία", "απαγωγή", "απήγαγαν", "βιασμός", "κακοποίηση", "σφαγή", "τρομοκρατική επίθεση",
            "πεθαίνει", "σκοτώνει", "επιτίθεται", "επιτέθηκε", "δηλητηρίαση", "δηλητηριάστηκε", "έγκλημα",
            "εγκλήματα", "τραγωδία", "αγνοούμενος", "εξαφάνιση", "βομβάρδισε", "βομβαρδίζει", "σκοτώνουν"
        ],
        "en": [
            "attacking", "bombings", "bombardment", "bombarded", "destruction", "destroyed", "killed", "killing",
            "dead", "died", "dies", "death", "deaths", "fatal", "fatalities", "murder", "murdered", "homicide",
            "war", "airstrike", "shelling", "bombing", "explosion", "massacre", "genocide", "shooting", "gunman",
            "stabbing", "stabbed", "wounded", "injured", "injuries", "victim", "disaster", "earthquake",
            "wildfire", "flood", "hurricane", "tsunami", "abuse", "assault", "raped", "kidnapped", "abduction",
            "casualties", "invasion", "hostage", "plane crash", "train crash", "outbreak", "epidemic", "pandemic",
            "cancer", "kills", "attack", "attacks", "attacked", "poisoned", "poisoning", "crime", "crimes",
            "tragedy", "missing", "disappearance", "bombed", "bombs", "shot", "slain", "floods", "victims",
            "suicide", "drowned"
        ],
        "es": [
            "muerto", "muerta", "muertos", "murió", "murieron", "muerte", "muertes", "falleció", "fallecido",
            "mató", "mataron", "asesinato", "homicidio", "guerra", "ataque", "atentado", "bombardeo", "explosión",
            "tiroteo", "apuñalado", "apuñalamiento", "herido", "heridos", "víctima", "víctimas", "catástrofe",
            "terremoto", "inundación", "tsunami", "huracán", "cáncer", "epidemia", "pandemia", "secuestro",
            "violación", "abuso", "masacre", "derrumbe", "accidente mortal", "accidente grave", "muere", "mueren",
            "mata", "matan", "ataques", "ataca", "atacan", "atacó", "atacado", "envenenado", "envenenamiento",
            "crimen", "crímenes", "tragedia", "desaparecido", "desaparición", "bombardea", "bombardeó",
            "bombardeado", "bombardean", "muertas", "asesinada"
        ],
        "fi": [
            "kuoli", "kuolivat", "kuollut", "kuolema", "surmattu", "surmasi", "surmasivat", "tappoi", "tappoivat",
            "murha", "murhattu", "sota", "hyökkäys", "hyökkäykset", "isku", "pommi-isku", "räjähdys",
            "ampumavälikohtaus", "ampuminen", "ammuttiin", "puukotus", "puukotettu", "loukkaantui",
            "loukkaantunut", "haavoittui", "uhri", "uhrit", "vakava onnettomuus", "kuolonkolari", "katastrofi",
            "maanjäristys", "tulva", "hurrikaani", "tsunami", "syöpä", "epidemia", "pandemia", "sieppaus",
            "kidnapattu", "raiskaus", "seksuaalinen hyväksikäyttö", "joukkosurma", "terrori-isku",
            "itsemurhapommi", "kuolee", "kuolevat", "tappaa", "tappavat", "hyökkää", "hyökkäsi", "hyökättiin",
            "myrkytys", "myrkytetty", "rikos", "rikokset", "tragedia", "kadonnut", "katoaminen", "pommitti",
            "pommittaa"
        ],
        "fr": [
            "mort", "morts", "morte", "mortes", "décès", "décédé", "est mort", "mourir", "tué", "tuée", "tués",
            "tue", "tuent", "meurtre", "assassiné", "assassinat", "homicide", "guerre", "attaque", "attentat",
            "attentats", "bombardement", "explosion", "fusillade", "poignardé", "blessé", "blessés", "victime",
            "victimes", "catastrophe", "séisme", "tremblement de terre", "inondation", "ouragan", "tsunami",
            "cancer", "épidémie", "pandémie", "enlèvement", "enlevé", "viol", "abus", "maltraitance", "massacre",
            "déraillement", "prise d'otage", "tuerie", "meurt", "meurent", "attaques", "attaqué", "empoisonné",
            "empoisonnement", "crime", "crimes", "tragédie", "disparu", "disparition", "bombardé", "bombarde",
            "tuées", "guerres"
        ],
        "he": [
            "נהרג", "נהרגה", "נהרגו", "הרוג", "הרוגים", "מת", "מתה", "מתו", "מוות", "נפטר", "נפטרו", "רצח", "נרצח",
            "נרצחה", "נרצחו", "פיגוע", "מלחמה", "מלחמות", "תקיפה", "מתקפה", "הפצצה", "פיצוץ", "ירי", "ירי המוני",
            "דקירה", "נפצע", "נפצעו", "פצוע", "פצועה", "קורבן", "תאונה קטלנית", "אסון", "רעידת אדמה", "הצפה",
            "הוריקן", "צונאמי", "סרטן", "מגפה", "חטיפה", "נחטף", "נחטפו", "אונס", "התעללות", "טבח", "התרסקות",
            "התמוטטות מבנה", "תוקף", "תקף", "הותקף", "הורעל", "הרעלה", "פשע", "פשעים", "טרגדיה", "נעדר", "היעלמות",
            "הפציץ", "מפציץ", "הורג", "מתים"
        ],
        "hi": [
            "मौत", "मौतें", "मृत्यु", "मृत", "मरे", "मरा", "मारे गए", "मारा गया", "हत्या", "हत्याएं", "युद्ध",
            "हमला", "हमले", "हमलों", "विस्फोट", "विस्फोटों", "धमाका", "धमाके", "बम विस्फोट", "गोलीबारी",
            "गोली चली", "चाकूबाजी", "घायल", "घायलों", "घायल हो गए", "पीड़ित", "पीड़ितों", "दुर्घटना", "हादसा",
            "हादसे", "आपदा", "भूकंप", "बाढ़", "सुनामी", "कैंसर", "महामारी", "अपहरण", "अपहृत", "बलात्कार",
            "यौन शोषण", "दुर्व्यवहार", "नरसंहार", "आतंकवादी हमला", "आतंकी हमला", "तबाही", "जान गंवाई", "मरता",
            "मरते", "मारता", "मारते", "जहर", "जहरखुरानी", "अपराध", "अपराधों", "त्रासदी", "लापता", "गुमशुदा",
            "गायब", "बमबारी", "बम गिराए"
        ],
        "hr": [
            "umro", "umrla", "umrli", "smrt", "smrti", "mrtav", "mrtva", "mrtvi", "ubijen", "ubijena", "ubijeni",
            "ubio", "ubojstvo", "rat", "napad", "napadi", "bombardiranje", "eksplozija", "pucnjava", "izbo",
            "izboden", "ozlijeđen", "ozlijeđeni", "ozlijeđenih", "ranjen", "ranjeni", "žrtva", "žrtve",
            "smrtonosna nesreća", "teška nesreća", "katastrofa", "potres", "poplava", "uragan", "tsunami",
            "karcinom", "epidemija", "pandemija", "otmica", "otet", "silovanje", "zlostavljanje", "masakr",
            "teroristički napad", "umire", "umiru", "ubija", "ubijaju", "napada", "napao", "napadnut", "otrovan",
            "trovanje", "zločin", "zločini", "tragedija", "nestao", "nestanak", "bombardirao", "bombardira"
        ],
        "hu": [
            "meghalt", "halál", "halálos", "elhunyt", "megölt", "gyilkosság", "meggyilkolt", "háború", "támadás",
            "robbantás", "robbanás", "bombázás", "lövöldözés", "késelés", "leszúrt", "sérült", "sérültek",
            "megsérült", "megsérültek", "sebesült", "sebesültek", "áldozat", "áldozatok", "halálos baleset",
            "súlyos baleset", "katasztrófa", "földrengés", "árvíz", "árvizek", "hurrikán", "szökőár",
            "rákbetegség", "járvány", "világjárvány", "elrablás", "elrabolt", "elrabolták", "erőszak",
            "megerőszakolt", "megerőszakolás", "bántalmazás", "mészárlás", "terrortámadás", "meghal", "meghalnak",
            "megöl", "megölnek", "támad", "megtámad", "megtámadták", "megtámadott", "bombáz", "bombázott",
            "mérgezés", "mérgezett", "bűntény", "bűntények", "tragédia", "eltűnt", "eltűnés"
        ],
        "id": [
            "tewas", "meninggal", "meninggal dunia", "wafat", "kematian", "terbunuh", "membunuh", "pembunuhan",
            "dibunuh", "bunuh diri", "perang", "serangan bom", "serangan udara", "serangan teror",
            "serangan jantung", "pengeboman", "ledakan bom", "ledakan gas", "penembakan", "penikaman", "ditikam",
            "korban", "korban jiwa", "korban tewas", "terluka", "luka parah", "kecelakaan maut",
            "kecelakaan pesawat", "bencana", "gempa", "gempa bumi", "banjir", "tsunami", "angin topan", "kanker",
            "epidemi", "pandemi", "wabah", "penculikan", "diculik", "pemerkosaan", "pelecehan seksual",
            "penganiayaan", "kekerasan", "pembantaian", "terorisme", "tanah longsor", "tabrakan maut", "menyerang",
            "membom", "dibom", "diracuni", "keracunan", "meracuni", "kejahatan", "tragedi", "hilang", "menghilang",
            "orang hilang"
        ],
        "it": [
            "morto", "morta", "morti", "morte", "è morto", "sono morti", "decesso", "deceduto", "ucciso", "uccisa",
            "uccisi", "uccide", "uccidono", "omicidio", "omicidi", "assassinato", "strage", "guerra", "attacco",
            "attacchi", "attentato", "esplosione", "sparatoria", "accoltellato", "accoltellamento", "ferito",
            "feriti", "vittima", "vittime", "incidente mortale", "incidente grave", "catastrofe", "terremoto",
            "alluvione", "uragano", "tsunami", "cancro", "epidemia", "pandemia", "sequestro", "rapito", "stupro",
            "abuso", "maltrattamenti", "disastro", "naufragio", "muore", "muoiono", "attacca", "attaccano",
            "attaccato", "avvelenato", "avvelenamento", "crimine", "crimini", "tragedia", "scomparso", "scomparsa",
            "bombarda", "bombardato", "uccise", "guerre"
        ],
        "ja": [
            "死亡事故", "死亡者", "死亡した", "死者", "死者数", "亡くなった", "遺体", "殺害", "殺害された", "殺人事件", "殺人犯", "殺された", "銃撃", "射殺",
            "刺殺", "負傷者", "重傷", "戦争", "内戦", "侵攻", "空爆", "爆撃", "爆発事故", "テロ事件", "虐殺", "誘拐", "虐待", "性的暴行", "自殺",
            "地震が起き", "大地震", "大震災", "津波", "洪水", "土砂崩れ", "噴火", "倒壊", "墜落事故", "末期がん", "がんで死亡", "心臓発作", "脳卒中", "急病",
            "パンデミック", "死亡する", "殺害する", "攻撃", "攻撃した", "攻撃する", "毒殺", "中毒死", "毒物混入", "犯罪", "悲劇", "惨劇", "行方不明", "行方不明者",
            "失踪", "爆撃した", "爆撃する"
        ],
        "ko": [
            "사망", "사망자", "사망했다", "숨졌다", "죽음", "살해", "살해된", "살인", "살인사건", "살인자", "전쟁", "폭격", "폭발", "폭탄", "테러", "총격",
            "흉기 난동", "부상자", "중상", "피해자", "사상자", "대형 교통사고", "사고사", "익사", "재난", "지진", "홍수", "산사태", "암", "말기암",
            "심장마비", "뇌졸중", "패혈증", "납치", "성폭행", "강간", "성학대", "학대", "가정폭력", "성폭력", "학살", "대량학살", "자살", "참사", "사망한다",
            "죽는다", "죽인다", "살해한다", "공격", "공격한다", "공격당했다", "독살", "중독사", "독살됐다", "범죄", "비극", "실종", "실종자", "폭격했다",
            "폭격한다"
        ],
        "ms": [
            "mati", "meninggal", "meninggal dunia", "kematian", "terbunuh", "membunuh", "bunuh diri", "pembunuhan",
            "dibunuh", "perang", "serangan udara", "serangan jantung", "serangan bom", "diserang", "pengeboman",
            "letupan", "penembakan", "ditembak", "tikaman", "ditikam", "cedera", "kecederaan", "kritikal",
            "mangsa", "kemalangan maut", "bencana", "gempa bumi", "banjir", "tsunami", "taufan", "tanah runtuh",
            "kanser", "wabak", "pandemik", "penculikan", "diculik", "rogol", "dirogol", "penderaan", "didera",
            "keganasan", "pembantaian", "pengganas", "terorisme", "nahas", "nahas kapal terbang", "koma", "mayat",
            "jenazah", "menyerang", "mengebom", "dibom", "diracuni", "keracunan", "meracuni", "jenayah", "tragedi",
            "hilang", "menghilang", "orang hilang"
        ],
        "nb": [
            "død", "døde", "dødelig", "drept", "drepte", "dreper", "drap", "myrdet", "mord", "krig", "angrep",
            "angrepet", "bombet", "bombeangrep", "eksplosjon", "skutt", "skyting", "skyteepisode", "knivstukket",
            "knivstikking", "såret", "offer", "alvorlig ulykke", "storulykke", "katastrofe", "jordskjelv", "flom",
            "oversvømmelse", "orkan", "tsunami", "kreft", "epidemi", "pandemi", "bortført", "kidnappet",
            "bortføring", "voldtekt", "voldtatt", "misbruk", "mishandling", "massakre", "masseskyting",
            "terrorangrep", "terror", "selvmordsangrep", "tragedie", "flystyrt", "togulykke", "dødsulykke", "vold",
            "dør", "angriper", "bomber", "forgiftet", "forgiftning", "forbrytelse", "forbrytelser", "savnet",
            "forsvunnet", "forsvinning"
        ],
        "nl": [
            "dood", "doden", "overleden", "overleed", "gestorven", "stierf", "doodde", "vermoord", "moord",
            "oorlog", "aanval", "aanvallen", "aanslag", "explosie", "beschieting", "schietpartij", "neergeschoten",
            "doodgeschoten", "steekpartij", "neergestoken", "gewond", "slachtoffer", "slachtoffers",
            "ernstig ongeluk", "ramp", "aardbeving", "overstroming", "overstromingen", "orkaan", "tsunami",
            "kanker", "epidemie", "pandemie", "ontvoerd", "ontvoering", "verkracht", "verkrachting", "misbruik",
            "mishandeling", "bloedbad", "terreuraanslag", "terrorisme", "vliegramp", "treinramp", "sterft",
            "doodt", "valt aan", "viel aan", "aangevallen", "bombardeert", "bombardeerde", "gebombardeerd",
            "vergiftigd", "vergiftiging", "misdaad", "misdaden", "tragedie", "vermiste", "vermissing", "verdwenen"
        ],
        "pl": [
            "zmarł", "zmarli", "zginął", "śmierć", "śmierci", "zabity", "zabił", "zabójstwo", "morderstwo",
            "zamordowany", "strzelanina", "postrzelony", "zadźgany", "ranny", "ofiara", "ofiary", "wojna",
            "wybuch gazu", "zamach", "atak terrorystyczny", "atak zbrojny", "atak rakietowy", "katastrofa",
            "trzęsienie ziemi", "powódź", "tsunami", "zawalenie", "katastrofa lotnicza", "rak", "epidemia",
            "pandemia", "porwanie", "porwany", "gwałt", "zgwałcony", "przemoc", "wykorzystywanie seksualne",
            "znęcanie", "masakra", "śmiertelny wypadek", "poważny wypadek", "umiera", "umierają", "zabija",
            "zabijają", "atakuje", "atakują", "zaatakował", "zaatakowany", "zatruty", "zatrucie", "przestępstwo",
            "przestępstwa", "tragedia", "zaginiony", "zaginięcie", "bombarduje", "bombardował", "zbombardowany"
        ],
        "pt": [
            "ataque", "ataques", "atacaram", "atacar", "bombardeio", "bombardeios", "bombardearam", "destruição",
            "destruído", "destruiu", "morte", "morto", "mortos", "morreu", "morreram", "falecido", "faleceu",
            "matou", "mataram", "assassinado", "assassinato", "guerra", "atentado", "ataque terrorista",
            "ataque cardíaco", "explosão", "tiroteio", "esfaqueado", "ferido", "vítima", "acidente fatal",
            "tragédia", "terramoto", "terremoto", "inundação", "tsunami", "furacão", "cancro", "câncer",
            "epidemia", "pandemia", "sequestro", "rapto", "violação", "estupro", "abuso sexual", "maus-tratos",
            "massacre", "naufrágio", "despenhamento", "descarrilamento", "morre", "morrem", "mata", "matam",
            "ataca", "atacam", "atacou", "atacado", "bombardeia", "bombardeou", "bombardeado", "envenenado",
            "envenenamento", "crime", "crimes", "desaparecido", "desaparecida", "desaparecimento",
            "vítimas", "feridos", "mortes", "morta", "assassinada", "guerras", "suicídio", "enchente", "incêndio",
            "baleado"
        ],
        "ro": [
            "murit", "moarte", "morți", "mort", "deces", "decedat", "ucis", "uciși", "omor", "omorât", "asasinat",
            "homicid", "război", "atentat", "bombardament", "explozie", "atac armat", "atac terorist", "împușcat",
            "împușcătură", "înjunghiat", "înjunghiere", "rănit", "victimă", "accident grav", "accident mortal",
            "catastrofă", "cutremur", "inundație", "uragan", "tsunami", "prăbușire de avion", "naufragiu",
            "deraiere", "cancer", "epidemie", "pandemie", "răpire", "răpit", "viol", "abuz", "maltratare",
            "masacru", "terorism", "tragedie", "moare", "mor", "ucide", "ucid", "atacă", "atacat", "bombardează",
            "bombardat", "otrăvit", "otrăvire", "crimă", "crime", "dispărut", "dispariție"
        ],
        "ru": [
            "погиб", "погибли", "погибший", "гибель", "смерть", "умер", "умерли", "убит", "убиты", "убийство",
            "убил", "расстрел", "ранен", "ранены", "жертва", "жертв", "война", "атака", "нападение", "обстрел",
            "бомбардировка", "взрыв", "теракт", "стрельба", "пострадали", "пострадавшие", "катастрофа",
            "крупная авария", "дтп с погибшими", "крушение", "землетрясение", "наводнение", "обрушение",
            "авиакатастрофа", "рак", "эпидемия", "пандемия", "похищение", "изнасилование", "насилие", "избиение",
            "резня", "умирает", "умирают", "убивает", "убивают", "атакует", "атакуют", "атаковал", "атакован",
            "отравлен", "отравление", "преступление", "преступления", "трагедия", "пропавший", "исчезновение",
            "бомбит", "бомбил", "разбомблен"
        ],
        "sk": [
            "zomrel", "zomreli", "smrť", "smrti", "zahynul", "zahynuli", "zabil", "zabili", "zabitý", "vražda",
            "zavraždený", "vraždenie", "vojna", "ozbrojený útok", "teroristický útok", "výbuch", "explózia",
            "masová streľba", "streľba na ľudí", "postrelený", "bodnutý", "zranený", "obeť", "obetí",
            "smrteľná nehoda", "vážna nehoda", "havária", "katastrofa", "zemetrasenie", "povodeň", "záplavy",
            "tsunami", "rakovina", "epidemia", "pandémia", "únos", "unesený", "znásilnenie", "znásilnený",
            "sexuálne zneužívanie", "týranie", "masaker", "zrútenie budovy", "tragédia", "zomiera", "zomierajú",
            "zabíja", "zabíjajú", "útočí", "zaútočil", "napadol", "napadnutý", "bombarduje", "bombardoval",
            "otrava", "otrávený", "zločin", "zločiny", "nezvestný", "zmiznutie"
        ],
        "sv": [
            "död", "dödad", "dödade", "dödar", "dödsoffer", "dödsolycka", "dog", "avlidit", "avlidna", "avled",
            "krig", "väpnat angrepp", "flygattack", "bombning", "explosion", "skjutning", "skjuten", "knivskuren",
            "knivattack", "sårad", "offer", "svår olycka", "allvarlig olycka", "katastrof", "jordbävning",
            "översvämning", "orkan", "tsunami", "cancer", "epidemi", "pandemi", "kidnappad", "kidnappning",
            "bortförd", "våldtäkt", "våldtagen", "misshandel", "övergrepp", "massaker", "masskjutning",
            "terrordåd", "terrorattack", "tragedi", "flygkrasch", "tågolycka", "mord", "mördad", "dör",
            "attackerar", "attackerade", "attackerad", "bombar", "bombade", "bombad", "förgiftad", "förgiftning",
            "brott", "försvunnen", "försvinnande", "saknad"
        ],
        "th": [
            "เสียชีวิต", "ตายคาที่", "ตายหมู่", "ตายโหง", "ฆาตกรรม", "ฆ่าตัวตาย", "ฆ่าล้างเผ่าพันธุ์", "ถูกสังหาร",
            "สังหารหมู่", "ถูกยิง", "ยิงกัน", "ยิงถล่ม", "กราดยิง", "ถูกแทง", "ทำร้ายร่างกาย", "ล่วงละเมิดทางเพศ",
            "ข่มขืนกระทำชำเรา", "ทารุณกรรม", "ลักพาตัว", "ค้ามนุษย์", "ศพ", "สงคราม", "สู้รบ", "โจมตีทางอากาศ",
            "ทิ้งระเบิด", "เหตุระเบิด", "ระเบิดฆ่าตัวตาย", "แผ่นดินไหว", "สึนามิ", "อุทกภัย", "น้ำท่วมฉับพลัน",
            "เหตุดินถล่ม", "ภัยพิบัติ", "ภัยธรรมชาติ", "เครื่องบินตก", "รถไฟตกราง", "เรือล่ม", "อุบัติเหตุร้ายแรง",
            "อุบัติเหตุหมู่", "จมน้ำเสียชีวิต", "มะเร็ง", "หัวใจวาย", "หัวใจล้มเหลว", "เส้นเลือดในสมองแตก",
            "โรคระบาด", "การระบาดใหญ่", "ไข้หวัดนก", "วัณโรค", "พิษสุนัขบ้า", "บาดเจ็บสาหัส", "อาการสาหัส",
            "โคม่า", "โจมตี", "ถูกโจมตี", "วางยาพิษ", "อาชญากรรม", "โศกนาฏกรรม", "บุคคลสูญหาย", "หายสาบสูญ",
            "ถูกระเบิด"
        ],
        "tr": [
            "öldü", "ölüm", "ölü", "hayatını kaybetti", "yaşamını yitirdi", "öldürüldü", "öldürdü", "cinayet",
            "katledildi", "katliam", "soykırım", "savaş", "bombalı saldırı", "silahlı saldırı", "bıçaklı saldırı",
            "terör saldırısı", "terör", "gaz patlaması", "vuruldu", "bıçaklandı", "yaralandı", "yaralı",
            "feci kaza", "ölümlü trafik kazası", "uçak kazası", "doğal afet", "deprem", "sel", "heyelan",
            "tsunami", "kanser", "salgın", "pandemi", "çocuk istismarı", "tecavüz", "adam kaçırma", "rehin alma",
            "kötü muamele", "şiddet", "cinsel saldırı", "işkence", "enkaz altında", "ölür", "ölürler", "öldürür",
            "öldürürler", "saldırır", "saldırdı", "saldırıya uğradı", "zehirlenme", "zehirlendi", "suç", "suçlar",
            "trajedi", "kayıp", "kayboldu", "kaybolma", "bombaladı", "bombalanan", "bombalar"
        ],
        "uk": [
            "загинув", "загинули", "смерть", "помер", "вбито", "вбитий", "вбивство", "вбив", "війна",
            "ракетна атака", "збройний напад", "обстріл", "вибух", "теракт", "стрілянина", "розстріл", "поранений",
            "постраждали", "постраждалі", "жертва", "катастрофа", "смертельна аварія", "авіакатастрофа",
            "землетрус", "повінь", "цунамі", "рак", "епідемія", "пандемія", "викрадення", "викрадений",
            "зґвалтування", "зґвалтований", "насильство", "жорстоке поводження", "знущання", "масове вбивство",
            "різанина", "трагедія", "обвал будівлі", "зник безвісти", "постраждав", "померли", "помирає",
            "помирають", "вбиває", "вбивають", "атакує", "атакують", "атакував", "атакований", "отруєний",
            "отруєння", "злочин", "злочини", "зник", "зникнення", "бомбить", "бомбив", "розбомблений"
        ],
        "vi": [
            "chết", "tử vong", "thiệt mạng", "qua đời", "tử nạn", "bị giết", "giết người", "sát hại", "án mạng",
            "thảm sát", "diệt chủng", "chiến tranh", "chiến sự", "nội chiến", "khủng bố", "đánh bom", "không kích",
            "pháo kích", "nổ súng", "xả súng", "trúng đạn", "bị thương", "thương vong", "trọng thương",
            "nguy kịch", "hôn mê", "nạn nhân", "lật xe", "rơi máy bay", "đắm tàu", "sập nhà", "sạt lở", "lũ quét",
            "lũ lụt", "thiên tai", "thảm họa", "động đất", "sóng thần", "ung thư", "dịch bệnh", "đại dịch",
            "bắt cóc", "cưỡng hiếp", "hiếp dâm", "lạm dụng", "bạo hành", "ngược đãi", "đánh đập", "tự sát",
            "tự tử", "buôn người", "tấn công", "bị tấn công", "ngộ độc", "bị đầu độc", "tội phạm", "thảm kịch",
            "mất tích", "biến mất", "bị đánh bom"
        ],
        "zh-Hans": [
            "死亡人数", "死亡事故", "遇难者", "遇害", "丧生", "身亡", "去世", "病逝", "罹难", "死者", "遗体", "谋杀", "杀人案", "杀害", "枪击", "枪杀",
            "持刀伤人", "爆炸事件", "重伤", "伤亡", "恐怖袭击", "恐怖分子", "空袭", "战争", "屠杀", "遭到轰炸", "绑架案", "性侵案", "虐待", "家庭暴力", "自杀",
            "空难", "严重车祸", "坠机", "沉船", "溺水", "发生地震", "洪灾", "山体滑坡", "泥石流", "海啸灾害", "火山喷发", "自然灾害", "矿难", "疫情", "癌症",
            "心脏病发作", "袭击者", "发动袭击", "遭到袭击", "遇袭", "投毒", "中毒身亡", "犯罪", "罪行", "悲剧", "失踪", "失踪者", "投弹", "战机轰炸"
        ],
        "zh-Hant": [
            "死亡人數", "死亡事故", "罹難者", "遇害", "喪生", "身亡", "去世", "病逝", "罹難", "死者", "遺體", "謀殺", "殺人案", "殺害", "槍擊", "槍殺",
            "持刀傷人", "爆炸事件", "重傷", "傷亡", "恐怖襲擊", "恐怖分子", "空襲", "戰爭", "屠殺", "遭到轟炸", "綁架案", "性侵案", "虐待", "家庭暴力", "自殺",
            "空難", "嚴重車禍", "墜機", "沉船", "溺水", "發生地震", "洪災", "山崩", "土石流", "海嘯災害", "火山噴發", "自然災害", "礦災", "疫情", "癌症",
            "心臟病發作", "襲擊者", "發動襲擊", "遭到襲擊", "遇襲", "投毒", "中毒身亡", "犯罪", "罪行", "悲劇", "失蹤", "失蹤者", "投彈", "戰機轟炸"
        ],
    ]
}
