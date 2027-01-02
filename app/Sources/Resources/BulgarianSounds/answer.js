// Ours: a whole answer -> its sentences with the sounds the voice takes. In order: what the author's rules cannot
// read (#12, 1.4.2, main.swift, English words), marks of stress by the use of a word, the author's rules, his stress model.
// `mark` needs the whole answer: whether "добави" is a request shows in the sentences around it.
import{PY_SPACE,createG2P,parseMultiLex}from"./text.js";import{aloneText}from"./normalize.js";import{Lexicon}from"./lexicon.js";import{createStress}from"./stress.js";

// Regular expressions as in Python: \b, \w and \s know every letter. Write \w and \s only inside [].
const WORD = String.raw`\p{L}\p{N}_`;
const EDGE = `(?:(?<=[${WORD}])(?![${WORD}])|(?<![${WORD}])(?=[${WORD}]))`;
const re = (p, flags = "gu") => new RegExp(p.replaceAll("\\b", EDGE).replaceAll("\\w", WORD).replaceAll("\\s", PY_SPACE).replaceAll("\\d", "\\p{Nd}"), flags);
const set = s => new Set(s.split(" "));

function createAnswer({tables: T, acronyms, numbers, vocabulary, multi, english}) {
  const S = {};
  for (const [k, v] of Object.entries(T)) if (typeof v === "string") S[k] = set(v);

  // MARK: What the author's rules cannot read

  const LETTER = Object.fromEntries(T.letters.split(" ").map((name, i) => [String.fromCharCode(65 + i), name]));
  const ISSUE = re(String.raw`(номер[\s]+)?#(\d+)`, "giu");
  const VERSION = re(String.raw`\b(?:(версия(?:та)?)[\s]+)?v?(\d+(?:\.\d+){2,3})(?![\w.]*\d)`, "giu");
  const DATE = re(String.raw`^\d\d?\.\d\d?\.(19|20)\d\d$`, "u");
  const FILE = re(String.raw`\b([\w\-]+)\.(${T.files.replaceAll(" ", "|")})\b`);
  const SIZE = re(String.raw`(\d)[\s]*(${Object.keys(T.unit).join("|")})\b`);
  const ARROW = re(String.raw`[\s]*(?:->|→|=>)[\s]*`);
  const ABOUT = re(String.raw`~[\s]*(?=\d)`);
  const SLASH = re(String.raw`(\b(?:км|м|km)/(?:ч|сек|с|h)\b)|(?<=[\p{L}\p{Nl}\p{No}_])/(?=[\p{L}\p{Nl}\p{No}_])`);   // his rules read "км/ч"
  const ENDING = re(String.raw`\b([A-Za-z]+)[\-‑]([а-я]{1,4})\b`);
  const UPDATED = re(String.raw`\bupdate[\-‑](н[ае][а-я]{0,3}|ва[а-я]{0,3})\b`, "giu");                                                     // the verb: update-нах, update-на, update-вам
  const CAPITALS = re(String.raw`\b[A-Z]{2,5}\b`);
  const own = w => Object.hasOwn(T.own, w.toLowerCase()) ? T.own[w.toLowerCase()] : null;

  function step(t) {
    return t.replace(ISSUE, "номер $2")
      .replace(VERSION, (all, word, v) => DATE.test(v) ? all : (word ? word + " " : "") + v.replaceAll(".", " точка "))
      .replace(FILE, "$1 точка $2")
      .replace(SIZE, (_, n, u) => n + " " + T.unit[u])
      .replace(ARROW, " към ").replace(ABOUT, "около ").replaceAll("~", "").replace(SLASH, (_, unit) => unit ?? " ")
      .replace(UPDATED, "ъпд+ейт$1")
      .replace(ENDING, (all, w, end) => {                                    // build-ът, deploy-а: one word in Bulgarian letters
        let s = own(w);
        if (s === null) return all;
        if (s.endsWith("й") && "аъ".includes(end[0])) { s = s.slice(0, -1); end = "я" + end.slice(1); }
        return s + end;
      })
      .replace(CAPITALS, w => S.wordlike.has(w) ? w : [...w].map(c => LETTER[c]).join(" "))
      .replace(/([A-Za-z]+)(['’]s(?![A-Za-z]))?/g, (all, w, s) => { const o = own(w); return o === null ? all : o + (s ? "с" : ""); });
  }

  // MARK: Marks of stress

  const NO_BARE = set("р+еп м+ърджн депл+о дипл+о");                         // stems that are no word by themselves
  const bare = w => w.replaceAll("+", "");
  const WORDS = new Map, REQUEST = new Map, FACT = new Map;
  for (const [w, ends] of Object.entries(T.words))
    for (const e of [...NO_BARE.has(w) ? [] : [""], ...ends.split(" ").filter(Boolean)]) WORDS.set(bare(w + e), w + e);
  for (const w of S.request) REQUEST.set(bare(w), bare(w).slice(0, -1) + "+и");
  for (const w of S.fact) FACT.set(bare(w), w);
  const TOKEN = re(String.raw`[А-Яа-яЀЍѐѝ+]+|[A-Za-z]+|\d+(?:[.:,]\d+)*|[\s]+|[^]`);
  const TENS = {20: "двайсет", 30: "трийсет", 40: "четирсет", 50: "педесет", 60: "шейсет", 70: "седемдесет", 80: "осемдесет", 90: "деведесет"};
  const I_DID = /^..+[аеиуя]х(ме)?$/u, DOER = /^...+(ът|ят)$/u;              // качих, направихме; скриптът, вторият
  const SPACE = re("^[\\s]+$", "u"), LETTERS = /^\p{L}/u, DIGITS = /^\p{Nd}+$/u;
  const doer = x => x === "той" || x === "тя" || DOER.test(x);
  const some = (words, list) => words.some(x => list.has(x));
  // The words tell what somebody else did ("да върна", "ще добави" do not).
  const story = ws => ws.some((x, i) => doer(x) || ((S.he_did.has(x) || S.either.has(x) || REQUEST.has(x) || FACT.has(x) || (x.endsWith("ше") && !S.not_did.has(x)))
    && !ws.slice(Math.max(0, i - 2), i).some(y => y === "да" || y === "ще")));

  function mark(text) {
    const t = text.match(TOKEN) ?? [], ix = [...t.keys()].filter(i => !SPACE.test(t[i]));   // places of everything but spaces
    const w = ix.map(i => t[i].toLowerCase()), n = w.length;
    const at = k => w[k] ?? "", word = k => LETTERS.test(at(k)), num = k => DIGITS.test(at(k)) ? Number(at(k).normalize("NFKC")) || 0 : 0;
    const number = k => num(k) >= 2 || S.count.has(at(k));
    const put = (k, m) => { t[ix[k]] = m; };                                  // small letters: "Л+огин" is read as the letter Л and "огин"
    const sayTwo = k => {                                                     // "2 ч+аса" would be "две": the author's number rule no longer knows the noun
      const v = num(k);
      if (v === 2) t[ix[k]] = "два"; else if (v > 20 && v < 100 && v % 10 === 2) t[ix[k]] = TENS[v - 2] + " и два";
    };
    const start = Array(n).fill(0);                                           // the first place of each word's sentence
    for (let k = 1; k < n; k++) start[k] = ".!?…;".includes(w[k - 1]) || t.slice(ix[k - 1], ix[k]).join("").includes("\n") ? k : start[k - 1];

    // 1. number + "работи", "опита": the noun, when the number is an object or is counted; the verb after a label and its number
    for (let k = 1; k < n; k++) {
      if (w[k] !== "работи" && w[k] !== "опита" || !(number(k - 1) || /^\p{Nd}/u.test(w[k - 1]))) continue;
      const j = k - 1, a = start[k];
      let b = j > a ? at(j - 1) : "";
      if (["ми", "му", "им", "ни", "ти"].includes(b) && j - 2 >= a) b = at(j - 2);   // "Остават ми две работи"
      const before = j - 2 >= a ? at(j - 2) : "";
      // "Тези две работи", "Имаш ли 2 работи"; not "От тези два работи само първият"
      const these = at(j) !== "два" && (b === "тези" && !S.these_not.has(before) || b === "ли" && S.have.has(before));
      const object = number(j) && (S.counts.has(b) || I_DID.test(b) || these || (["да", "ще"].includes(before) && word(j - 1)));
      if (S.label.has(b) && /(4|7|10|11)$/.test(w[j])) { put(k, w[k] === "работи" ? "раб+оти" : "оп+ита"); continue; }   // "Сървър 4 работи": only these go wrong
      const many = ["но", "а", "и", ","].includes(b) && S.many.has(at(at(k + 1) === "не" ? k + 2 : k + 1)) && !num(j);   // "..., но две работи не ми харесват"
      const first = j === a && !num(j);
      if (w[k] === "работи" && (object || many || first)) put(k, "р+аботи");
      if (w[k] === "опита" && (object || number(j) && S.counts_tries.has(b) || first)) { sayTwo(j); put(k, "+опита"); }
    }

    // 2. number + "часа"
    for (let k = 1; k < n; k++) {
      if (w[k] !== "часа" || !number(k - 1) || num(k - 1) > 23) continue;
      const j = k - 1, a = start[k], b = j > a ? at(j - 1) : "", before = w.slice(a, j);
      let i = j - 1;                                                          // back over "около", "само", "ми" to the verb
      while (i > a && S.between.has(w[i])) i--;
      const v = i >= a ? w[i] : "";
      let took = v.startsWith("отне");
      if ((v === "до" || v === "към") && i - 1 >= a) took = w[i - 1].startsWith("отне") || (S.between.has(w[i - 1]) && at(i - 2).startsWith("отне"));
      const prev = j - 2 >= a ? at(j - 2) : "", verb = prev === "е" && j - 3 >= a ? at(j - 3) : prev;
      const length = took || S.lasted.has(v) || ["с", "със", "всеки", "последните", "следващите", "първите"].includes(b)
        || b === "до" && before.some(x => /^(съкрат|намал|увелич)/.test(x));
      const event = ["напомня", "аларма", "среща"].find(e => before.some(x => x.startsWith(e)));
      const was = prev === "е" || prev === "беше";
      const time = b === "е" && ["вече", "сега", "часът"].includes(prev) && (!word(k + 1) || S.day_part.has(at(k + 1)))
        || b === "за" && was && (event === "напомня" || event === "аларма" || event === "среща" && num(j) >= 13)
        || b === "от" && was && event === "среща" || b === "до" && S.until.has(verb);
      if (length || time) { sayTwo(j); put(k, length ? "ч+аса" : "час+а"); }
    }

    // 3. a request to the person: needs a sign of a request, or a sentence that begins with the verb while nobody else was spoken of
    let spoke = "";                                                           // so far: "you" = a request was found, "other" = somebody else did something
    for (let a = 0, e; a < n; a = e) {
      for (e = a; e < n && start[e] === a;) e++;
      const s = w.slice(a, e), comma = s.indexOf(",");
      let last = -1;                                                          // the place of the last request in this sentence
      const please = s[0] === "моля";
      const ifs = comma >= 0 && (s[0] === "ако" || s[0] === "за" && s[1] === "да" && s.slice(2, comma).some(x => x.endsWith("ш") && !S.not_you.has(x)));
      for (let k = a; k < e; k++) {
        if (S.sure.has(w[k])) { last = k; continue; }
        if (!REQUEST.has(w[k])) continue;
        let j = k, lead = false, strong = false;
        while (j > a && (S.lead.has(w[j - 1]) || S.lead_strong.has(w[j - 1]) || (w[j - 1] === "ти" && j - 2 >= a && S.lead_strong.has(w[j - 2])))) {
          lead = true; strong ||= S.lead_strong.has(w[j - 1]); j--;
        }
        const first = j === a, begins = first || [",", ":", "—", "–", "-"].includes(w[j - 1]);
        if (["се", "ли", "впечатление"].includes(at(k + 1))) continue;
        let fact = false;                                                     // "Направи го скриптът", "Изпрати го системата", "Отвори го Докер"
        for (const x of w.slice(k + 1, e)) { if (S.stop.has(x) || !LETTERS.test(x)) break; fact ||= doer(x); }
        if (["го", "я", "ги", "му"].includes(at(k + 1)) && k + 2 < e && (/..т[аое]$/u.test(w[k + 2]) || /^\p{Lu}/u.test(t[ix[k + 2]]))) fact = true;
        if (fact) continue;
        const rest = w.slice(k + 1, e), asks = rest.findIndex(x => S.asks.has(x)), head = asks < 0 ? rest : rest.slice(0, asks);
        const thenSure = rest.some((x, i) => x === "и" && i + 1 < rest.length
          && (S.sure.has(rest[i + 1]) || (["ми", "го", "я", "ги"].includes(rest[i + 1]) && S.sure.has(rest[i + 2]))));
        let ok;
        if (last >= 0) ok = !some(w.slice(last + 1, j), S.blocks) && !story(w.slice(last + 1, j)) && (begins || lead);   // "Отвори файла и добави ключа"
        else if (please) ok = begins;                                         // "Моля, отвори файла"
        else if (ifs) ok = begins && !first;                                  // "Ако не стане, отвори файла"
        else if (w.slice(j, k).includes("моля") || w.slice(j, k).includes("ти")) ok = begins;
        else if (first) ok = thenSure || spoke === "you" || !(spoke === "other" || number(k + 1) || S.reports.has(w[k]) || some(rest, S.then)
          || story(head.filter(x => !REQUEST.has(x) && !S.either.has(x))));
        else ok = begins && strong && spoke !== "other" && some(w.slice(a, j), S.offer) && !story(w.slice(a, j));   // "Мога да я върна, но първо направи копие"
        if (ok) { last = k; put(k, REQUEST.get(w[k])); }
      }
      if (last >= 0) spoke = "you"; else if (story(s)) spoke = "other";
    }

    // 4. "качи", "свали": the voice always says the request; after a doer, or after да, ще, ако, it is not one
    for (let k = 1; k < n; k++) {
      if (!FACT.has(w[k])) continue;
      const a = start[k];
      let j = k - 1;
      while (j > a && S.small.has(w[j])) j--;
      if (j >= a && (doer(w[j]) || S.fact_after.has(w[j]))) put(k, FACT.get(w[k]));
    }
    // 5. the word list
    for (let k = 0; k < n; k++) if (WORDS.has(w[k])) put(k, WORDS.get(w[k]));
    return t.join("");
  }

  // MARK: English words

  const PARTS = /(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])/;
  function look(w) {                                                          // the list is one long text: a look takes a millisecond, a table of it a second
    const i = english.indexOf("\n" + w + "\t");
    return i < 0 ? null : english.slice(i + w.length + 2, english.indexOf("\n", i + 1));
  }
  const said = new Map;
  function say(w) {
    w = w.normalize("NFD").replace(/[\u0300-\u036f]/g, "").replaceAll("’", "'").replace(/[^A-Za-z']/g, "");
    if (!w) return "";
    if (!said.has(w)) said.set(w, (() => {
      const k = w.toLowerCase(), known = own(k) ?? look(k);
      if (known !== null) return /[а-я]/.test(known) ? spelled.textToIpa(known) : known;   // Bulgarian letters, or the sounds themselves
      if (k.endsWith("'s")) return say(w.slice(0, -2)) + "s";
      const parts = w.split(PARTS);
      return parts.length > 1 ? parts.map(say).join(" ") : spelled.textToIpa(k);
    })());
    return said.get(w);
  }

  // MARK: The author's rules

  const lex = new Lexicon(numbers, vocabulary);
  const author = {lex, acr: {bg: new Map(Object.entries(acronyms.bg)), latin: new Map(Object.entries(acronyms.latin))}, multi: parseMultiLex(multi)};
  const spelled = createG2P(author);
  const g2p = createG2P({...author, enIpa: {has: () => true, get: words => words.split(" ").map(say).join(" ")}});
  const stress = createStress({vocabText: vocabulary, lex, g2p});

  // As the author's `_sentences`: a piece shorter than 20 signs goes with the next one.
  function sentences(text) {
    const out = [];
    let cur = "";
    for (const p of text.replace(re("[\\s]+"), " ").trim().match(re(String.raw`[^.!?…]+[.!?…]*["»“”]?[\s]*`)) ?? []) {
      cur = (cur + " " + p).trim();
      if ([...cur].length >= 20) { out.push(cur); cur = ""; }
    }
    return (cur ? [...out, cur] : out).flatMap(parts);
  }

  // #3698: the memory a sentence takes grows with its length: 40 seconds of speech took 700 MB. So a longer one goes in parts:
  // after a comma or a dash, else between two words, never after a short one ("в", "на"), which is said with the next.
  const LONGEST = 220;
  function parts(s) {
    const out = [];
    while (s.length > LONGEST) {
      const head = s.slice(0, Math.min(LONGEST, s.length - 20));
      const at = [/^[^]{60,}[,;:—–](?= )/, /^[^]{60,}[^ ]{3}(?= )/, /^[^]+/].map(r => head.match(r)?.[0].length).find(Boolean);
      out.push(s.slice(0, at).trim()); s = s.slice(at).trim();
    }
    return [...out, s];
  }

  return {
    step, mark,
    // -> what the stress model is asked, for each sentence (null: nothing to ask), and the state `finish` needs.
    prepare(answer) { const t = mark(step(answer)); return stress.prepare((aloneText(t) ?? t).trim()); },
    // best: for each sentence the place of the stressed vowel of each word.
    finish(state, best) {
      const {voice} = stress.finish(state, best.map(b => b && b.map(k => [k, 1])));
      return sentences(voice).map(text => ({text, sounds: g2p.textToIpa(text)}));
    },
  };
}
export{createAnswer};
