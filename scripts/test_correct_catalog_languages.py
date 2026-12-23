import unittest

from scripts.correct_catalog_languages import country_of, language_of, script_of, ROOT


class CorrectCatalogLanguagesTests(unittest.TestCase):
    def test_the_script_of_a_name_settles_its_language(self):
        for name, country, language in (
            ("ひろすき【切り抜き】", "japan", "ja"), ("รวมหัว ทีวี", "thailand", "th"),
            ("يوميات عسولة", "turkey", "ar"), ("Новый день", None, "ru"),
            ("Україна сьогодні", None, "uk"), ("子耘每日新鮮事", "taiwan", "zh"),
        ):
            self.assertEqual(language_of(name, script_of(name), country), language, name)

    def test_a_shared_script_claims_nothing(self):
        self.assertIsNone(language_of("پښتو خبرونه", "arabic", "pakistan"))
        self.assertIsNone(language_of("Новости дома", "cyrillic", "ukraine"))
        self.assertIsNone(language_of("東京物語", "han", None))

    def test_a_few_foreign_letters_say_nothing(self):
        self.assertIsNone(script_of("BBC News"))
        self.assertIsNone(script_of("Learn Japanese Podcast 日本"))

    def test_the_country_is_the_folder(self):
        self.assertEqual(country_of(ROOT / "90_countries/japan/japan.opml"), "japan")
        self.assertIsNone(country_of(ROOT / "03_Entertainment/03_Entertainment.opml"))


if __name__ == "__main__":
    unittest.main()
