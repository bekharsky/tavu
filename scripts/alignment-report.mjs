import fs from "node:fs";
import path from "node:path";
import { issues, changedRows, checkRows } from "./alignment-review.mjs";

const [, , dir = "target/alignment-audit", baseline] = process.argv;
const read = file => JSON.parse(fs.readFileSync(file, "utf8"));
const esc = s => s.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
const percent = v => v == null ? "—" : (100*v).toFixed(2) + "%";
const metric = ({quality:q, ms, labels}) =>
  [percent(q.sourceCoverage),percent(q.targetCoverage),percent(q.lowSimilarityFraction),ms+" мс",esc(labels ?? "—")]
    .map(v => "<td>"+v+"</td>").join("");
function line(row, cls) {
  const cells = ["source","target"].map((key,i) => {
    const label = row[key].map(id => id+1).join(", ");
    return '<td><small>'+label+'</small> '+esc(row.texts[i])+'</td>';
  });
  return '<tr class="'+cls+'">'+cells.join("")+'<td>'+(row.score?.toFixed(3) ?? "—")+'</td></tr>';
}
function context(rows, {start,end,before}) {
  let html = "<table>";
  if (before) html += before.map(r => line(r,"old")).join("");
  for (let i=Math.max(0,start-1); i<=Math.min(rows.length-1,end+1); i++) {
    if (i===start+1 && end-start>2) {
      html += '<tr><td colspan="3">… ещё '+(end-start-1)+' …</td></tr>';
      i=end;
    }
    html += line(rows[i],i>=start && i<=end ? "focus" : "");
  }
  return html+"</table>";
}
const summary = [], sections = [], headingTests = [];
function stability(data) {
  const test = data?.stress?.find(s => s.name === "headings");
  if (!test?.total) return "<td>—</td><td>—</td>";
  return `<td>${test.total-test.unchanged} из ${test.total}</td><td>${percent(test.unchanged/test.total)}</td>`;
}
let bookIndex = 0;
for (const file of fs.readdirSync(dir).filter(f => f.endsWith(".json")).sort()) {
  const data = read(path.join(dir,file));
  const {name, rows} = data;
  const old = baseline && read(path.join(baseline,file));
  const same = old && data.keys.every((key,i) => key === old.keys[i]);
  const changed = same && changedRows(data,old);
  const checks = data.checks;
  const previousChecks = old && checks && checkRows(checks, old.rows);
  const id = "book"+bookIndex++;
  summary.push('<tr><td><a href="#'+id+'">'+esc(name)+'</a></td>'+metric(data)+'</tr>');
  if (old) summary.push('<tr class="old"><td>Ранее</td>'+metric(old)+'</tr>');
  if (data.stress?.some(s => s.name === "headings")) {
    headingTests.push(`<tr><td><a href="#${id}">${esc(name)}</a></td>${stability(same ? old : undefined)}${stability(data)}</tr>`);
  }
  const {weak,long,gaps} = issues(rows);
  if (checks) {
    const items = checks.map((c,i) => {
      const status = c.ok ? "✓" : "✗";
      const before = previousChecks ? " (ранее " + (previousChecks[i].ok ? "✓" : "✗") + ")" : "";
      return "<li>" + status + before + " " + esc(c.set + " · " + (c.source ?? "—") + " / " + (c.target ?? "—")) + "</li>";
    }).join("");
    sections.push('<section id="'+id+'"><h2>'+esc(name)+'</h2><details><summary>Контрольные примеры</summary><ul>'+items+'</ul></details>');
  }
  const groups = [
    ["Низкое сходство",weak], ["Длинные пропуски",gaps], ["Разница в длине",long]
  ];
  if (changed) groups.unshift(["Изменённые группы по оригиналу ("+changed.length+"), первые 20",changed.slice(0,20)]);
  sections.push((checks ? '' : '<section id="'+id+'"><h2>'+esc(name)+'</h2>')+
    (!same && old ? '<p>Границы предложений изменились. Сравнение контрольных примеров приведено выше.</p>' : '')+groups.map(([title,items]) => '<details><summary>'+title+'</summary>'+
      items.map(item => context(rows,item)).join("")+'</details>').join("")+
    '<a href="#top">К сводке ↑</a></section>');
}
if (!sections.length) throw Error("No audit files in " + dir);
const html = `<!doctype html><html lang="ru"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Сверка Tavu</title><style>
body{max-width:1080px;margin:3rem auto;padding:0 1rem;color:#20312e;background:#faf9f5;font:16px/1.5 system-ui}
a,small{color:#246154}section{border-top:1px solid #ccc;padding:1rem 0;margin-top:2rem}
table{width:100%;border-collapse:collapse;background:white;margin:1rem 0;font-size:15px}
td,th{padding:.6rem;vertical-align:top;text-align:left;border:1px solid #ddd;overflow-wrap:anywhere}
section td:nth-child(-n+2){width:46%}.focus{background:#e2f1e8}.old{background:#f9e9d8}
summary{cursor:pointer;font-weight:600;padding:.6rem 0}details{margin-bottom:.5rem}div{overflow:auto}
</style><body id="top"><h1>Сверка Tavu</h1>
${headingTests.length ? `<h2>Если убрать заголовки перевода</h2>
<p>Сравниваем связи с обычным изданием в каждом прогоне. Устойчивость показывает долю исходных фрагментов, сохранивших тот же перевод. Это не оценка точности. Связи с удалёнными заголовками исключены.</p>
<div><table><tr><th>Издания</th><th>Расхождений раньше</th><th>Устойчивость раньше</th><th>Расхождений сейчас</th><th>Устойчивость сейчас</th></tr>
${headingTests.join("")}</table></div><h2>Обычные издания</h2>` : ""}
<p>Покрытие показывает долю фрагментов с парой. Слабыми считаются пары со сходством ниже 0,18.
Разметка охватывает только начало двух книг и требует проверки человеком. Каждый список содержит до 20 участков.</p>
<div><table><tr><th>Издания</th><th>Покрытие оригинала</th><th>Покрытие перевода</th><th>Слабые пары</th><th>Время выравнивания</th><th>Связи по разметке</th></tr>
${summary.join("")}</table></div>
<p>Зелёным выделен проверяемый фрагмент, белым — контекст. Нумерация фрагментов начинается с 1.
Справа указано косинусное сходство. Прочерк означает отсутствие пары.
${baseline ? "Бежевым показаны прежние результаты." : ""}</p>
${sections.join("")}</body></html>`;
fs.writeFileSync(path.join(dir,"index.html"),html);
console.log(path.join(dir,"index.html"), bookIndex);
