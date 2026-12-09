import { describe, test, expect } from "bun:test";
import { wordEditDistance, formatAlignment, normalize, countPrefixErrors, assertTranscript } from "./helpers";

describe("wordEditDistance", () => {
    test("both empty", () => {
        const r = wordEditDistance([], []);
        expect(r.matches).toBe(0);
        expect(r.substitutions).toBe(0);
        expect(r.insertions).toBe(0);
        expect(r.deletions).toBe(0);
        expect(r.ops).toEqual([]);
    });

    test("perfect match", () => {
        const r = wordEditDistance(["a", "b", "c"], ["a", "b", "c"]);
        expect(r.matches).toBe(3);
        expect(r.substitutions).toBe(0);
        expect(r.insertions).toBe(0);
        expect(r.deletions).toBe(0);
        expect(r.ops).toEqual(["match", "match", "match"]);
    });

    test("single substitution", () => {
        const r = wordEditDistance(["a"], ["b"]);
        expect(r.matches).toBe(0);
        expect(r.substitutions).toBe(1);
        expect(r.insertions).toBe(0);
        expect(r.deletions).toBe(0);
        expect(r.refAlign).toEqual(["a"]);
        expect(r.streamAlign).toEqual(["b"]);
    });

    test("single insertion (extra stream word)", () => {
        const r = wordEditDistance(["a"], ["a", "b"]);
        expect(r.matches).toBe(1);
        expect(r.insertions).toBe(1);
        expect(r.deletions).toBe(0);
        expect(r.substitutions).toBe(0);
    });

    test("single deletion (missing ref word)", () => {
        const r = wordEditDistance(["a", "b"], ["a"]);
        expect(r.matches).toBe(1);
        expect(r.deletions).toBe(1);
        expect(r.insertions).toBe(0);
        expect(r.substitutions).toBe(0);
    });

    test("substitution in middle", () => {
        const r = wordEditDistance(["a", "b", "c"], ["a", "x", "c"]);
        expect(r.matches).toBe(2);
        expect(r.substitutions).toBe(1);
        expect(r.refAlign).toEqual(["a", "b", "c"]);
        expect(r.streamAlign).toEqual(["a", "x", "c"]);
    });

    test("empty ref, all insertions", () => {
        const r = wordEditDistance([], ["a", "b"]);
        expect(r.insertions).toBe(2);
        expect(r.matches).toBe(0);
        expect(r.deletions).toBe(0);
    });

    test("empty stream, all deletions", () => {
        const r = wordEditDistance(["a", "b"], []);
        expect(r.deletions).toBe(2);
        expect(r.matches).toBe(0);
        expect(r.insertions).toBe(0);
    });

    test("mixed operations", () => {
        // ref:    "the cat sat on the mat"
        // stream: "the dog sat on a mat here"
        const ref = ["the", "cat", "sat", "on", "the", "mat"];
        const stream = ["the", "dog", "sat", "on", "a", "mat", "here"];
        const r = wordEditDistance(ref, stream);
        expect(r.matches).toBe(4); // the, sat, on, mat
        expect(r.substitutions).toBe(2); // cat->dog, the->a
        expect(r.insertions).toBe(1); // here
        expect(r.deletions).toBe(0);
    });

    test("op counts sum to alignment length", () => {
        const ref = ["a", "b", "c", "d"];
        const stream = ["a", "x", "y", "d", "e"];
        const r = wordEditDistance(ref, stream);
        expect(r.matches + r.substitutions + r.insertions + r.deletions).toBe(r.ops.length);
    });
});

describe("formatAlignment", () => {
    test("all matches", () => {
        const r = wordEditDistance(["a", "b"], ["a", "b"]);
        expect(formatAlignment(r)).toBe("a b");
    });

    test("substitution renders correctly", () => {
        const r = wordEditDistance(["world"], ["car"]);
        expect(formatAlignment(r)).toBe("[~world\u2192car~]");
    });

    test("insertion renders correctly", () => {
        const r = wordEditDistance(["a"], ["a", "extra"]);
        expect(formatAlignment(r)).toContain("{+extra+}");
    });

    test("deletion renders correctly", () => {
        const r = wordEditDistance(["a", "b"], ["a"]);
        expect(formatAlignment(r)).toContain("[-b-]");
    });

    test("mixed operations", () => {
        const r = wordEditDistance(["hello", "world"], ["hello", "car"]);
        expect(formatAlignment(r)).toBe("hello [~world\u2192car~]");
    });
});

describe("countPrefixErrors", () => {
    test("clean prefix", () => {
        const r = wordEditDistance(["a", "b", "c", "d"], ["a", "b", "c", "x"]);
        expect(countPrefixErrors(r)).toBe(0);
    });

    test("lost first word counts even when coverage would pass", () => {
        const ref = Array.from({ length: 22 }, (_, i) => `w${i}`);
        const r = wordEditDistance(ref, ref.slice(1));
        expect(r.matches).toBe(21); // 95.5% coverage
        expect(countPrefixErrors(r)).toBe(1);
    });

    test("substitutions in the prefix count, insertions do not consume it", () => {
        const r = wordEditDistance(["a", "b", "c", "d"], ["x", "extra", "b", "y", "d"]);
        expect(countPrefixErrors(r)).toBe(2); // a->x, c->y; "extra" is an insertion
    });

    test("assertTranscript gates on maxPrefixErrors only when set", () => {
        const ref = Array.from({ length: 22 }, (_, i) => `w${i}`).join(" ");
        const stream = Array.from({ length: 21 }, (_, i) => `w${i + 1}`).join(" ");
        const ungated = assertTranscript(stream, ref, { minCoverage: 90, maxWer: 10 }, "prefix-ungated");
        expect(ungated.prefixErrors).toBe(1);
        expect(ungated.passed).toBe(true);
        const gated = assertTranscript(stream, ref, { minCoverage: 90, maxWer: 10, maxPrefixErrors: 0 }, "prefix-gated");
        expect(gated.prefixErrors).toBe(1);
        expect(gated.passed).toBe(false);
    });
});

describe("normalize", () => {
    test("lowercases and strips punctuation", () => {
        expect(normalize("Hello, World!")).toBe("hello world");
    });

    test("preserves apostrophes", () => {
        expect(normalize("it's we're")).toBe("it's we're");
    });

    test("collapses whitespace", () => {
        expect(normalize("  hello   world  ")).toBe("hello world");
    });
});
