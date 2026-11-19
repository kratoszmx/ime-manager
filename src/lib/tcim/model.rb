# frozen_string_literal: true

module TCIM
  # Dynamic-model dumps (`repair dump` writes model.txt lines COUNT|FLAG|SEQUENCE, tokens as [ID], <s> or
  # </s>) and the repair plans repair.m applies: {"word": W, "entries": [{"seq": [...], "count": N}]}.
  module Model
    EPSILON = 0.00001

    module_function

    # {[flag, sequence] => count}, summing duplicate lines.
    def records(path)
      result = Hash.new(0.0)
      File.foreach(path) do |line|
        count, flag, sequence = line.chomp.split('|', 3)
        raise Error, 'invalid model record' unless sequence && flag.match?(/\A\d+\z/)

        value = Float(count, exception: false)
        raise Error, 'invalid count' unless value&.finite? && value >= 0

        result[[flag, sequence]] += value
      end
      result
    end

    def read_plan(path) = JSON.parse(File.read(path))

    # Zero plan for every positive record ending with one of the token suffixes (e.g. 12; 34,56; <s>,78
    # for sentence start), longest sequences first within each suffix; written to OUT. WORD is the
    # suffixes' last word, as repair.m requires. Returns the number of planned records.
    def extract(dump, out, word, suffixes)
      before = records(dump)
      entries = suffixes.flat_map do |suffix|
        tail = suffix.split(',').map do |t|
          next t if t == '<s>'

          id = Integer(t, 10, exception: false)
          raise Error, "invalid suffix token #{t}: use token IDs or <s>" unless id&.positive?

          "[#{id}]"
        end
        ends = ->(seq) { seq.split.last(tail.size) == tail }
        raise Error, 'unexpected target record flag' if before.any? { |(flag, seq), v| flag != '0' && ends.call(seq) && v.positive? }

        before.select { |(flag, seq), v| flag == '0' && ends.call(seq) && v.positive? }
              .map { |(_, seq), _| { seq: seq.split, count: 0 } }.sort_by { |x| -x[:seq].size }
      end
      File.write(out, JSON.pretty_generate(word: word, entries: entries))
      entries.size
    end

    # Every word a deploy must resolve to a token ID: WORD plus the plans' words and plain-word tokens.
    def plan_words(word, plans)
      words = [word]
      plans.each do |path|
        plan = read_plan(path)
        words << plan['word'] unless plan['word'].to_s.empty?
        plan.fetch('entries').each { |e| words.concat(e.fetch('seq').reject { |t| %w[<s> </s>].include?(t) || t.start_with?('[') }) }
      end
      words.uniq
    end

    # Records that differ by more than the float tolerance.
    def differing(before, after) = (before.keys | after.keys).select { |k| (before[k] - after[k]).abs > EPSILON }

    def equal(before_path, after_path)
      before, after = [before_path, after_path].map { |p| records(p) }
      differences = differing(before, after).size
      [{ before_records: before.size, after_records: after.size, differing_records: differences }, differences.zero?]
    end

    # Audits a repaired dump against its plans (repair.m format; IDS from `repair resolve`). Allowed:
    # planned records lowered to their count (0, or a floor); their shorter suffixes lowered only by the
    # engine's decrement cascade; preferred suffixes raised up to their floor; minimal support.
    # Returns [report, ok].
    def audit(before_path, after_path, ids_path, lower_path, prefer: nil, support: nil)
      before, after = [before_path, after_path].map { |p| records(p) }
      ids = JSON.parse(File.read(ids_path))
      encode = ->(s) { s.map { |w| %w[<s> </s>].include?(w) ? w : "[#{ids.fetch(w).fetch('id')}]" } }
      key = ->(seq) { ['0', seq.join(' ')] }
      lower_entries = read_plan(lower_path).fetch('entries')
      lowered = lower_entries.to_h { |e| [key.call(e['seq']), Float(e.fetch('count', 0))] }
      cascade = Hash.new(0.0)
      lower_entries.map { |e| e['seq'] }.each do |seq|
        (1...seq.size).each { |n| cascade[key.call(seq.drop(n))] += before[key.call(seq)].ceil unless lowered.key?(key.call(seq.drop(n))) }
      end
      preferred = Hash.new(0.0)
      if prefer
        plan = read_plan(prefer)
        plan.fetch('entries').each do |entry|
          valid = (1..4096).cover?(entry['count']) && entry['seq'].size <= 3 && entry['seq'].reject { |w| w == '</s>' }.last == plan['word']
          raise Error, 'invalid preference' unless valid

          seq = encode.call(entry['seq'])
          seq.size.times { |n| preferred[key.call(seq.drop(n))] += entry['count'] }
        end
      end
      supported = Hash.new(0.0)
      (support ? read_plan(support).fetch('entries') : []).each do |entry|
        raise Error, 'invalid support' unless entry['count'] == 1 && (1..2).cover?(entry['seq'].size)

        seq = encode.call(entry['seq'])
        seq.size.times { |n| supported[key.call(seq.drop(n))] += 1 } if before[key.call(seq)] < 1
      end
      changes = differing(before, after)
      unexpected = changes.reject do |k|
        delta = after[k] - before[k]
        if lowered.key?(k) then delta <= 0 && after[k] <= lowered[k] + EPSILON
        elsif cascade[k].positive? then delta <= 0 && -delta <= cascade[k] + 0.01
        elsif preferred[k].positive? then delta >= 0 && delta <= preferred[k] + 1
        else delta >= 0 && delta <= supported[k] + 0.0002
        end
      end
      remaining = lowered.count { |k, goal| after[k] > goal + EPSILON }
      report = { before_records: before.size, after_records: after.size, changed: changes.size,
                 target_reduced: changes.count { |k| lowered.key?(k) }, cascade_records: changes.count { |k| cascade[k].positive? },
                 preferred_records: changes.count { |k| preferred[k].positive? },
                 support_records: changes.count { |k| supported[k].positive? && preferred[k].zero? },
                 positive_target_records: remaining, unexpected_changes: unexpected.size }
      [report, unexpected.empty? && remaining.zero?]
    end
  end
end
