id: review
title: 模拟审稿
order: 8
role: strong
deps: profile, motivation, method, experiments, novelty, weaknesses
focus: all
desc: 按 ICLR 2027 审稿表格写一份完整、公正的审稿意见并打分
---
任务：基于前面所有分析和原文，按 ICLR 2027 的审稿表格写一份完整、公正、具体的审稿意见。要像一位认真负责的审稿人：既不吹捧，也不吹毛求疵；每条优缺点都要具体、可核实。

评分标准：
- 总评 Rating（1–4）：4 = Clear accept，3 = Leaning accept，2 = Leaning reject，1 = Clear reject
- Soundness / Presentation / Informativeness（1–3）：3 = 好，2 = 一般，1 = 差
- Confidence（1–4）：4 = 非常确定

请按以下结构输出：

## Summary
用 3–5 句概括论文做了什么、怎么做、主要结论。保持中立，不做评价。

## 分项评分
| 维度 | 分数 | 理由 |
覆盖 Soundness、Presentation、Informativeness 三项。

## Strengths
3–5 条，每条具体并标注出处。

## Weaknesses
3–6 条，按重要程度排序，每条具体、可操作，并标注出处。

## Questions for Authors
4–6 个问题。这些问题的答案要能实质改变你的评分。

## Rating
给出分数（1–4）和 2–3 句理由，说明哪些问题被解决后你会提高分数。

## Confidence
给出分数（1–4）和理由。

## 给 AC 的一句话
录用风险判断，以及这篇论文最关键的争议点。
