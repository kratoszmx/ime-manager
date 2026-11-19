# frozen_string_literal: true

module TCIM
  # Probe runs: JSONL, one row per corpus case, as `tcim run` writes them (caseIndex, context,
  # prefixTokens, input, expected, rank, demotedRank, top, pass; skipped for uncommittable prefixes).
  module Runs
    module_function

    def read(path) = File.readlines(path).map { |line| JSON.parse(line) }

    # A case whose expected word was ranked before and is now ranked lower or not at all.
    def worse?(before, after) = before['rank'].positive? && (after['rank'].zero? || after['rank'] > before['rank'])

    # Compares two runs of one corpus. Strict: no new failure and no worsened rank. ALLOW_NONFIRST
    # (contains-mode corpora): rank drops below first place are tolerated; lost first places are not.
    # CASES lists the worsened cases. Returns [report, ok].
    def compare(before_path, after_path, allow_nonfirst: false, cases: false)
      before, after = [before_path, after_path].map { |p| read(p) }
      same = before.size == after.size && before.zip(after).all? { |a, b| %w[caseIndex context input expected].all? { |k| a[k] == b[k] } }
      raise Error, 'case mismatch' unless same

      pairs = before.zip(after)
      added = pairs.count { |a, b| a['pass'] && !b['pass'] }
      worse = pairs.select { |a, b| worse?(a, b) }
      lost_first = pairs.count { |a, b| a['rank'] == 1 && b['rank'] != 1 }
      report = { cases: before.size, before_failures: before.count { |x| !x['pass'] }, after_failures: after.count { |x| !x['pass'] },
                 new_failures: added, worsened_ranks: worse.size, lost_first: lost_first }
      if cases
        report[:worsened] = worse.map do |a, b|
          { context: a['context'], input: a['input'], expected: a['expected'], rank_before: a['rank'], rank_after: b['rank'],
            top_before: Array(a['top']).first(4), top_after: Array(b['top']).first(4) }
        end
      end
      [report, added.zero? && lost_first.zero? && (allow_nonfirst || worse.empty?)]
    end

    def histogram(values) = values.tally.sort.to_h

    def leaders(rows, limit) = rows.map { |r| r['top'].first || '' }.tally.sort_by.with_index { |(_, n), i| [-n, i] }.first(limit).to_h

    # Overall and per-input rank histograms, leading candidates and the first FAILURES distinct failing
    # (prefix, input) pairs. DETAIL adds each case's leader per input (<start> = no prefix).
    def summary(path, failures: 40, detail: false)
      all = read(path)
      rows = all.reject { |r| r['skipped'] }
      failing = rows.reject { |r| r['pass'] }
      distinct = failing.uniq { |r| [r['prefixTokens'].join(' '), r['input']] }.first(failures)
      by_input = rows.group_by { |r| r['input'] }.transform_values do |v|
        entry = { cases: v.size, expected: v.first['expected'], ranks: histogram(v.map { |r| r['rank'] }),
                  demoted_ranks: histogram(v.map { |r| r['demotedRank'] }), leaders: leaders(v, 4) }
        entry[:leading] = v.map { |r| "#{r['context'].empty? ? '<start>' : r['context']}:#{r['top'].first || '-'}" } if detail
        entry
      end
      { cases: rows.size, skipped: all.size - rows.size, failures: failing.size, ranks: histogram(rows.map { |r| r['rank'] }),
        demoted_ranks: histogram(rows.map { |r| r['demotedRank'] }), leaders: leaders(rows, 8), by_input: by_input,
        failing: distinct.map { |r| { prefix: r['prefixTokens'].join(' '), input: r['input'], expected: r['expected'], rank: r['rank'], top: r['top'].first(5) } } }
    end
  end
end
