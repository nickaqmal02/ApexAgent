#!/usr/bin/env node
"use strict";
// Checks the site before it is uploaded (run by the workflow, and by hand: node check.js).
const fs = require("fs"), path = require("path");
const site = path.join(__dirname, "site");
const { SYSTEM, DELIVERY } = require(path.join(site, "data.js"));
const problems = [];
const bad = (m) => problems.push(m);
const has = (f) => fs.existsSync(path.join(site, f));

for (const [name, model] of [["SYSTEM", SYSTEM], ["DELIVERY", DELIVERY]]) {
  const [w, h] = model.size;
  const ids = new Set();
  for (const n of model.nodes) {
    if (ids.has(n.id)) bad(`${name}: two parts are called "${n.id}"`);
    ids.add(n.id);
    if (!has(`icons/${n.icon}.svg`)) bad(`${name}: ${n.id} uses a missing icon "${n.icon}"`);
    if (!n.name || !n.sub || !n.what || !Array.isArray(n.facts)) bad(`${name}: ${n.id} needs name, sub, what and facts`);
    if (n.x < 0 || n.y < 0 || n.x + 56 > w || n.y + 92 > h) bad(`${name}: ${n.id} is outside the diagram`);
  }
  for (const b of model.boxes) {
    ids.add(b.id);
    if (b.icon && !has(`icons/${b.icon}.svg`)) bad(`${name}: box ${b.id} uses a missing icon "${b.icon}"`);
    if (b.x < 0 || b.y < 0 || b.x + b.w > w || b.y + b.h > h) bad(`${name}: box ${b.id} is outside the diagram`);
  }
  // two parts must not sit on each other (icon plus its two lines of text)
  for (const a of model.nodes) for (const b of model.nodes) {
    if (a.id < b.id && Math.abs(a.x - b.x) < 150 && Math.abs(a.y - b.y) < 96) bad(`${name}: ${a.id} and ${b.id} overlap`);
  }
  const edgeIds = new Set();
  for (const e of model.edges) {
    if (edgeIds.has(e.id)) bad(`${name}: two arrows are called "${e.id}"`);
    edgeIds.add(e.id);
    for (const end of [e.from, e.to]) if (!ids.has(end)) bad(`${name}: arrow ${e.id} names an unknown part "${end}"`);
    if (!e.label) bad(`${name}: arrow ${e.id} has no label`);
    if (e.pts.length < 2) bad(`${name}: arrow ${e.id} needs two points or more`);
    e.pts.forEach((p, i) => {
      if (p[0] < 0 || p[1] < 0 || p[0] > w || p[1] > h) bad(`${name}: arrow ${e.id} leaves the diagram`);
      if (i && p[0] !== e.pts[i - 1][0] && p[1] !== e.pts[i - 1][1]) bad(`${name}: arrow ${e.id} has a slanted piece`);
    });
  }
  for (const f of model.flows) {
    if (!f.steps.length) bad(`${name}: flow ${f.id} has no steps`);
    for (const s of f.steps) {
      if (!s.text) bad(`${name}: flow ${f.id} has a step without words`);
      for (const id of s.edges) if (!edgeIds.has(id)) bad(`${name}: flow ${f.id} names an unknown arrow "${id}"`);
    }
  }
}

// The pages: every file they load is here; nothing inline and nothing from another site (the CSP would block it)
for (const page of ["index.html", "404.html"]) {
  if (!has(page)) { bad(`${page} is missing`); continue; }
  const html = fs.readFileSync(path.join(site, page), "utf8");
  for (const m of html.matchAll(/(?:src|href)="([^"]+)"/g)) {
    const ref = m[1];
    if (/^(https?:)?\/\//.test(ref)) bad(`${page} loads from another site: ${ref}`);
    else if (ref !== "/" && !has(ref.replace(/^\//, ""))) bad(`${page} loads a missing file: ${ref}`);
  }
  if (/<script(?![^>]*\bsrc=)[^>]*>/.test(html)) bad(`${page} has an inline script`);
  if (/<style[\s>]/.test(html) || /\sstyle="/.test(html)) bad(`${page} has an inline style`);
}
for (const f of ["app.js", "data.js"]) {
  const js = fs.readFileSync(path.join(site, f), "utf8");
  if (/https?:\/\/(?!www\.w3\.org\/2000\/svg)/.test(js)) bad(`${f} names another site`);
  if (/\.innerHTML|setAttribute\("style"|\beval\(/.test(js)) bad(`${f} uses something the page's security policy blocks`);
}
// Nothing private on a public page
const all = fs.readdirSync(site).filter(f => /\.(html|js|css)$/.test(f)).map(f => fs.readFileSync(path.join(site, f), "utf8")).join("\n");
if (/\b\d{12}\b/.test(all)) bad("a 12-digit number (an AWS account id?) is in the site");
if (/[\w.+-]+@[\w-]+\.[\w.]+/.test(all)) bad("an email address is in the site");
if (/lambda-url\.|ap-southeast-1_[A-Za-z0-9]+/.test(all)) bad("a private address or pool id is in the site");

if (problems.length) { console.error(problems.map(p => "✘ " + p).join("\n")); process.exit(1); }
console.log(`✔ ${SYSTEM.nodes.length + DELIVERY.nodes.length} parts, ${SYSTEM.edges.length + DELIVERY.edges.length} arrows, ${SYSTEM.flows.length} flows: all good`);
