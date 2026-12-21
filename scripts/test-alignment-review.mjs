import test from "node:test";
import assert from "node:assert/strict";
import { review, issues, changedRows, labelScore } from "./alignment-review.mjs";

const book = { segments: [{ text:"One" }, { text:"Two" }] };
const edition = { book, vectors:[1,0,0,1] };
const pair = (source,target) => ({source,target});
const split = [pair([0],[0]),pair([1],[1])];
const merged = [pair([0,1],[0]),pair([],[1])];

test("pooled cosine and unpaired text", () => {
  const {rows} = review(edition,edition,merged,2);
  assert.ok(Math.abs(rows[0].score - Math.SQRT1_2) < 1e-8);
  assert.deepEqual(rows[0].texts,["One Two","One"]);
  assert.equal(rows[1].score,null);
});

test("incomplete or duplicated input cannot produce an audit", () => {
  for (const pairs of [[split[0]],split.toReversed(),[...split,split[0]],[pair([],[])]])
    assert.throws(() => review(edition,edition,pairs,2));
});

test("keep opposite gaps distinct and provide separate weak contexts", () => {
  const gaps = [pair([0],[]),pair([1],[]),pair([],[0]),pair([],[1])];
  const {rows} = review(edition,edition,gaps,2);
  assert.deepEqual(issues(rows).gaps,[
    {start:0,end:1,side:"source"}, {start:2,end:3,side:"target"}
  ]);
  assert.equal(issues(rows).weak.length,0);
  assert.deepEqual(issues([.5,.1,.2,.3,.4,.5,.01].map(score =>
    ({score,texts:["a","b"]}))).weak.map(x=>x.start),[6,1]);
});

test("compare by source index despite shifted rows and refuse mismatched inputs", () => {
  const data = pairs => ({keys:["a","b"],rows:review(edition,edition,pairs,2).rows});
  assert.equal(changedRows(data(split),data(split)).length,0);
  assert.deepEqual(changedRows(data(split),data(merged)).map(x=>x.start),[1]);
  assert.throws(()=>changedRows(data(split),{...data(split),keys:["a","other"]}));
});

test("count labeled edges and reject stale text anchors", () => {
  const fixture = {labels:split,sourceAnchor:"One",targetAnchor:"One"};
  assert.equal(labelScore(fixture,book,book,merged),"1 из 2, лишних 1");
  assert.match(labelScore({...fixture,sourceAnchor:"Gone"},book,book,merged),/границы/);
});

test("story checks detect a shifted translation and preserve unpaired notes", () => {
  const { rows } = review(edition,edition,split,2);
  const checks = [{source:"One",target:"One"},{source:"One",target:"Two"}];
  return import("./alignment-review.mjs").then(({checkRows}) => {
    assert.deepEqual(checkRows(checks,rows).map(c=>c.ok),[true,false]);
    assert.throws(()=>checkRows([{source:"missing"}],rows));
  });
});

test("story anchors must resolve uniquely", async () => {
  const {checkStories} = await import("./alignment-review.mjs");
  assert.deepEqual(checkStories([{source:"One",target:"Two"}],book,book,split).map(c=>c.ok),[false]);
  assert.throws(()=>checkStories([{source:"o"}],{segments:[{text:"one"},{text:"two"}]},book,split));
});

test("a split translation must include both ends and exactly the expected group", async () => {
  const {checkStories, checkRows} = await import("./alignment-review.mjs");
  const checks = [{source:"One", target:"One", targetEnd:"Two", targetCount:2}];
  for (const [pairs, expected] of [[split,false], [[pair([0],[0,1]),pair([1],[])],true],
      [[pair([0,1],[0,1])],false]]) {
    assert.equal(checkStories(checks,book,book,pairs)[0].ok,expected);
    assert.equal(checkRows(checks,review(edition,edition,pairs,2).rows)[0].ok,expected);
  }
});
