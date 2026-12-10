"use strict";
// Draws the diagrams in data.js as SVG. No library, no network calls, no inline styles
// (the site's Content-Security-Policy allows only this folder's own files).

const NS = "http://www.w3.org/2000/svg";
const ICON = 56;

function svgEl(name, attrs, parent, text) {
  const e = document.createElementNS(NS, name);
  for (const k in attrs) e.setAttribute(k, attrs[k]);
  if (text !== undefined) e.textContent = text;
  if (parent) parent.appendChild(e);
  return e;
}
function htmlEl(name, cls, parent, text) {
  const e = document.createElement(name);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  if (parent) parent.appendChild(e);
  return e;
}

// One diagram. `onPick(node)` is called when a part is chosen.
function draw(svg, model, key, onPick) {
  const [w, h] = model.size;
  svg.setAttribute("viewBox", `0 0 ${w} ${h}`);
  svg.setAttribute("width", w);
  svg.setAttribute("height", h);

  const defs = svgEl("defs", {}, svg);
  for (const kind of ["", "hot"]) {
    const m = svgEl("marker", { id: `arrow-${key}${kind}`, viewBox: "0 0 10 10", refX: 9, refY: 5, markerWidth: 7, markerHeight: 7, orient: "auto-start-reverse" }, defs);
    svgEl("path", { d: "M0 0 10 5 0 10z", class: kind ? "head hot" : "head" }, m);
  }

  for (const b of model.boxes) {
    const g = svgEl("g", { class: b.soft ? "box soft" : "box" }, svg);
    svgEl("rect", { x: b.x, y: b.y, width: b.w, height: b.h, rx: b.soft ? 12 : 4 }, g);
    if (b.icon) {
      svgEl("image", { href: `icons/${b.icon}.svg`, x: b.x, y: b.y, width: 34, height: 34 }, g);
      svgEl("text", { x: b.x + 44, y: b.y + 22, class: "boxname" }, g, b.label);
      if (b.note) svgEl("text", { x: b.x + 132, y: b.y + 22, class: "boxnote" }, g, b.note);
    } else {
      svgEl("text", { x: b.x + b.w / 2, y: b.y + 19, class: "boxname", "text-anchor": "middle" }, g, b.label);
    }
  }

  const edges = {};
  const edgeLayer = svgEl("g", {}, svg);
  for (const e of model.edges) {
    const g = svgEl("g", { class: "edge", "data-id": e.id }, edgeLayer);
    const line = svgEl("path", { d: "M" + e.pts.map(p => p.join(" ")).join("L"), "marker-end": `url(#arrow-${key})` }, g);
    const anchor = e.anchor || "middle";
    const t = svgEl("text", { x: e.at[0], y: e.at[1], "text-anchor": anchor, class: "elabel" }, g, e.label);
    if (e.label2) svgEl("text", { x: e.at[0], y: e.at[1] + 15, "text-anchor": anchor, class: "elabel" }, g, e.label2);
    // the step number of the chosen flow sits just before the words
    const bx = anchor === "start" ? e.at[0] + 11 : anchor === "end" ? e.at[0] - 11 : e.at[0], by = e.at[1] - 22;
    const badge = svgEl("g", { class: "badge" }, g);
    const pill = svgEl("rect", { x: bx - 11, y: by - 11, width: 22, height: 22, rx: 11 }, badge);
    const num = svgEl("text", { x: bx, y: by + 4.5, "text-anchor": "middle" }, badge);
    edges[e.id] = { g, line, pill, num, bx, t };
  }

  const nodes = {};
  for (const n of model.nodes) {
    const g = svgEl("g", { class: "node", transform: `translate(${n.x} ${n.y})`, tabindex: 0, role: "button", "aria-label": `${n.name}, ${n.sub}` }, svg);
    svgEl("rect", { class: "hit", x: -46, y: -8, width: ICON + 92, height: ICON + 50, rx: 10 }, g);
    svgEl("rect", { class: "tile", x: 0, y: 0, width: ICON, height: ICON, rx: 5 }, g);
    svgEl("image", { href: `icons/${n.icon}.svg`, x: 0, y: 0, width: ICON, height: ICON }, g);
    svgEl("text", { x: ICON / 2, y: ICON + 18, "text-anchor": "middle", class: "nname" }, g, n.name);
    svgEl("text", { x: ICON / 2, y: ICON + 34, "text-anchor": "middle", class: "nsub" }, g, n.sub);
    const pick = () => onPick(n);
    g.addEventListener("click", pick);
    g.addEventListener("keydown", ev => { if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); pick(); } });
    nodes[n.id] = g;
  }

  // Light up some edges (id -> the step numbers to show on it); null = show everything normally
  function light(steps) {
    svg.classList.toggle("flow", !!steps);
    const on = new Set();
    for (const e of model.edges) {
      const mine = steps && steps[e.id];
      const part = edges[e.id];
      part.g.classList.toggle("hot", !!mine);
      part.line.setAttribute("marker-end", `url(#arrow-${key}${mine ? "hot" : ""})`);
      if (mine) {
        const text = mine.join(", "), wide = Math.max(22, 12 + text.length * 7);
        part.num.textContent = text;
        part.pill.setAttribute("width", wide);
        part.pill.setAttribute("x", part.bx - wide / 2);
        for (const end of [e.from, e.to]) {
          if (end === "apps") { on.add("mac"); on.add("win"); } else on.add(end);
        }
      }
    }
    for (const id in nodes) nodes[id].classList.toggle("on", on.has(id));
  }
  function chosen(id) {
    for (const k in nodes) nodes[k].classList.toggle("picked", k === id);
  }
  return { light, chosen };
}

function showPart(panel, n) {
  panel.textContent = "";
  const head = htmlEl("div", "parthead", panel);
  const img = htmlEl("img", "", head);
  img.src = `icons/${n.icon}.svg`; img.alt = ""; img.width = 40; img.height = 40;
  const names = htmlEl("div", "", head);
  htmlEl("h3", "", names, n.name);
  htmlEl("p", "sub", names, n.sub);
  htmlEl("p", "", panel, n.what);
  if (n.facts.length) {
    const ul = htmlEl("ul", "", panel);
    for (const f of n.facts) htmlEl("li", "", ul, f);
  }
}

function start() {
  const part = document.getElementById("part");
  const stepsBox = document.getElementById("steps");
  const tabs = document.getElementById("flows");

  const system = draw(document.getElementById("system"), SYSTEM, "s", n => { system.chosen(n.id); showPart(part, n); });
  const part2 = document.getElementById("part2");
  const delivery = draw(document.getElementById("delivery"), DELIVERY, "d", n => { delivery.chosen(n.id); showPart(part2, n); });

  function numbersFor(flow, only) {
    const map = {};
    flow.steps.forEach((s, i) => {
      if (only !== undefined && only !== i) return;
      for (const id of s.edges) (map[id] = map[id] || []).push(i + 1);
    });
    return map;
  }

  function choose(flow) {
    for (const b of tabs.children) b.setAttribute("aria-pressed", String(b.dataset.id === (flow ? flow.id : "")));
    stepsBox.textContent = "";
    if (!flow) {
      system.light(null);
      htmlEl("h3", "", stepsBox, "The whole system");
      htmlEl("p", "", stepsBox, "The apps work fully offline. The cloud is used for three optional things: an account, sharing a report as a web link, and the People list with nudges.");
      htmlEl("p", "", stepsBox, "Everything is written through one function and read through CloudFront. Nothing runs while nobody uses it. Choose a flow above to follow it step by step, or select any part of the diagram.");
      return;
    }
    system.light(numbersFor(flow));
    htmlEl("h3", "", stepsBox, flow.name);
    const ol = htmlEl("ol", "", stepsBox);
    flow.steps.forEach((s, i) => {
      const li = htmlEl("li", "", ol, s.text);
      li.tabIndex = 0;
      const only = () => system.light(numbersFor(flow, i));
      const all = () => system.light(numbersFor(flow));
      li.addEventListener("mouseenter", only); li.addEventListener("focus", only);
      li.addEventListener("mouseleave", all); li.addEventListener("blur", all);
    });
  }

  const add = (id, name, flow) => {
    const b = htmlEl("button", "", tabs, name);
    b.type = "button"; b.dataset.id = id;
    b.addEventListener("click", () => choose(flow));
  };
  add("", "Whole system", null);
  for (const f of SYSTEM.flows) add(f.id, f.name, f);

  const wanted = SYSTEM.flows.find(f => f.id === location.hash.slice(1));
  choose(wanted || null);
  const first = new URLSearchParams(location.search).get("part");
  const node = SYSTEM.nodes.find(n => n.id === first);
  if (node) { system.chosen(node.id); showPart(part, node); }
}

document.addEventListener("DOMContentLoaded", start);
