# High Quality como receita

Em 26/12/2026, a comparação de 300 turnos com todas as faixas abastecidas deu uma diferença máxima de 3 cards (1 ponto percentual). A abertura padrão do app continua usando High Quality. Este exercício compara a divisão dos turnos e deixa a medição no aparelho em aberto.

O arquivo [high-quality.feedmine](high-quality.feedmine) passou pelo validador do projeto. Para conferir a comparação, rode `python3 docs/superpowers/plans/receita-aberta/high_quality.py` na raiz do repositório. O script lê as marcas do catálogo e os intervalos de Showcase, confere a receita e simula as duas regras de distribuição com desempate pela ordem do arquivo. Cada peso é 100 dividido pelo intervalo da faixa, com duas casas decimais. A receita normaliza esses pesos.

| Faixa | Intervalos do High Quality | Créditos da receita | Diferença em pontos percentuais |
| --- | ---: | ---: | ---: |
| gem | 48 | 50 | 0.67 |
| arts | 14 | 13 | -0.33 |
| books | 13 | 13 | 0.0 |
| film | 9 | 9 | 0.0 |
| food | 9 | 9 | 0.0 |
| games | 4 | 3 | -0.33 |
| history | 18 | 17 | -0.33 |
| humour | 9 | 9 | 0.0 |
| ideas | 18 | 17 | -0.33 |
| money | 7 | 6 | -0.33 |
| music | 9 | 9 | 0.0 |
| nature | 9 | 9 | 0.0 |
| news | 26 | 27 | 0.33 |
| outdoors | 9 | 9 | 0.0 |
| people | 9 | 9 | 0.0 |
| science | 18 | 17 | -0.33 |
| sport | 6 | 6 | 0.0 |
| stories | 18 | 17 | -0.33 |
| technology | 9 | 9 | 0.0 |
| narrow | 4 | 5 | 0.33 |
| other | 34 | 37 | 1.0 |

## Limites da comparação

- A versão 1 não identifica as fontes pessoais como grupo. Para representá-las, o leitor teria de listar endereços. Esta comparação não inclui fontes pessoais.
- As etiquetas do catálogo identificam as escolhas editoriais. A receita não consegue dizer que uma descoberta de um tema deve evitar vir logo depois de outra faixa do mesmo tema.
- A classificação de assuntos estreitos usa as palavras e o vídeo da lista atual, em blocos que cabem no limite por condição. O arquivo não acompanha futuras mudanças dessa lista, e o tratamento de etiquetas normalizadas pode diferir.
- Fora das escolhas editoriais vale a nota mínima de 85. A regra de completar com as melhores fontes disponíveis quando há menos de 60, as chamadas promocionais descartadas por título, a ordem real de chegada, a disponibilidade e a alternância de fontes não fazem parte desta simulação.
- Para medir o resultado publicado, compare as primeiras 300 posições de uma edição de cada feed, com o mesmo catálogo, os mesmos filtros e conteúdo suficiente. Na edição do High Quality, classifique a fonte de cada card pela regra de Showcase. Na receita, use a coluna `published_card.lane`. Registre separadamente as faixas sem material.
