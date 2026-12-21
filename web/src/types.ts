export interface Segment { text: string; chapter: number; paragraph: number; kind: string }
export interface Book { title: string; language: string; chapters: string[]; segments: Segment[] }
export interface QualityReport { sourceCoverage: number; targetCoverage: number; meanSimilarity: number | null; lowSimilarityFraction: number | null; warnings: string[] }
export interface Pair { source: number[]; target: number[] }
export interface BookOptions {
  blocks: "paragraphs" | "short";
  font: 90 | 100 | 115 | 130;
  layout: "sequential" | "columns";
  translation: "subtle" | "equal";
}
export type WorkerRequest = { type: "run"; runId: number; source: ArrayBuffer; target: ArrayBuffer; options: BookOptions };
export type WorkerResponse = { runId: number } & (
  | { type: "progress"; stage: string; detail: string; value?: number }
  | { type: "done"; bytes: ArrayBuffer; title: string; pairs: number; gaps: number; quality: QualityReport; reading: { source: Segment[]; target: Segment[]; pairs: Pair[] } }
  | { type: "error"; message: string });
