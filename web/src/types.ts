export interface Segment { text: string; chapter: number; paragraph: number; kind: string }
export interface Book { title: string; language: string; chapters: string[]; segments: Segment[] }
export interface Pair { source: number[]; target: number[] }
export type WorkerRequest = { type: "run"; source: ArrayBuffer; target: ArrayBuffer };
export type WorkerResponse =
  | { type: "progress"; stage: string; detail: string; value?: number }
  | { type: "done"; bytes: ArrayBuffer; title: string; pairs: number; gaps: number; preview: { source: string; target: string }[] }
  | { type: "error"; message: string };
