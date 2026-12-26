// The list is asked for once, when somebody searches, and what they type never leaves the page.
{
  const words = JSON.parse(document.getElementById('words').textContent)
  const form = document.getElementById('finder'), box = document.getElementById('q')
  const said = document.getElementById('said'), hits = document.getElementById('hits')
  const LIMIT = 30
  const plain = s => s.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase()
  let list

  const load = () => list ??= fetch(words.list)
    .then(r => { if (!r.ok) throw new Error(r.status); return r.text() })
    .then(t => t.split('\n').map(line => ({ line, plain: plain(line) })))
    .catch(e => { list = undefined; throw e })

  form.addEventListener('submit', async event => {
    event.preventDefault()
    // An address is as good as a name: only its host is in the list.
    const typed = box.value.trim()
    const asked = plain(typed).replace(/^https?:\/\//, '').replace(/^www\./, '').replace(/\/.*$/, '').split(/\s+/).filter(Boolean)
    hits.replaceChildren()
    if (asked.join('').length < 2) { said.textContent = words.short; return }
    said.textContent = words.loading
    let all
    try { all = await load() } catch { said.textContent = words.failed; return }
    const found = all.filter(s => asked.every(w => s.plain.includes(w)))
    // Whoever types a whole name wants that one first.
    const whole = asked.join(' ')
    found.sort((a, b) => b.plain.startsWith(whole) - a.plain.startsWith(whole))
    said.textContent = !found.length ? words.none.replace('{q}', () => typed)
      : found.length === 1 ? words.one : words.found.replace('{n}', found.length.toLocaleString(words.locale))
        + (found.length > LIMIT ? '. ' + words.more.replace('{n}', LIMIT) : '')
    hits.replaceChildren(...found.slice(0, LIMIT).map(s => {
      const [name, host] = s.line.split('\t')
      const li = document.createElement('li'), b = document.createElement('b'), span = document.createElement('span')
      b.textContent = name; span.textContent = host
      li.append(b, span)
      return li
    }))
  })
}
