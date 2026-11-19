# frozen_string_literal: true

module TCIM
  # TCIM's learned dictionary (DynamicPhraseLexicon_zh_Hant_pinyin.db): table Words, every text column a
  # UTF-16LE blob; table Assist holds bookkeeping. Every read here is read-only.
  module Dictionary
    TARGET_MODES = %w[delete lower phrase].freeze
    ONE_WORD = '3200' # WordLengths of a one-word, two-character row

    module_function

    def query(db, sql)
      out = TCIM.sqlite(db, sql, options: %w[-readonly -json])
      out.strip.empty? ? [] : JSON.parse(out)
    end

    def text(hex) = hex && [hex].pack('H*').force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8)

    # Words rows, highest Seed first, text decoded; FILTER keeps rows whose surface contains it or whose
    # reading equals it.
    def words(db, filter = nil)
      rows = query(db, 'SELECT Identifier, Seed, hex(Reading) AS Reading, hex(Surface) AS Surface, hex(Syllables) AS Syllables, ' \
                       'hex(WordLengths) AS WordLengths, ReservedInteger FROM Words ORDER BY Seed DESC;')
      rows.map { |r| %w[Reading Surface Syllables WordLengths].each_with_object(r.dup) { |c, row| row[c] = text(r[c]) } }
          .select { |r| filter.nil? || r['Surface'].to_s.include?(filter) || r['Reading'] == filter }
    end

    # Audits a staged or installed dictionary against a repair's declared scope; raises Error on any
    # change outside it. GUARDS: comma-separated prefixes, each adding exactly PREFIX_insert and
    # PREFIX_update. TARGETS: SURFACE_HEX:READING_HEX:MODE, the only rows allowed to change. MODE is
    #   delete — every row removed; lower — rows kept, only Seed may drop;
    #   phrase — rows may be removed as duplicates, survivors keep everything but WordLengths, now one word.
    # READBACK allows TCIM to have advanced Assist.LastUpdateTime since BEFORE.
    def audit(before_db, after_db, guards, targets, readback: false)
      raise Error, 'usage: audit-dictionary BEFORE AFTER GUARD_PREFIXES SURFACE_HEX:READING_HEX:delete|lower|phrase...' if targets.empty?

      specs = targets.map do |t|
        surface, reading, kind = t.split(':')
        raise Error, "invalid target #{t}" unless TARGET_MODES.include?(kind)

        [surface.upcase, reading.upcase, kind]
      end
      sql = 'SELECT Identifier,Seed,hex(Reading) AS Reading,hex(Surface) AS Surface,hex(Syllables) AS Syllables,' \
            'hex(WordLengths) AS WordLengths,hex(ReservedString) AS ReservedString,ReservedInteger FROM Words ORDER BY Identifier;'
      before, after = [before_db, after_db].map { |db| query(db, sql) }
      of = ->(rows, s, r) { rows.select { |x| x['Surface'] == s && x['Reading'] == r } }
      targeted = ->(x) { specs.any? { |s, r, _| x['Surface'] == s && x['Reading'] == r } }
      raise Error, 'unrelated dictionary changes' unless before.reject(&targeted) == after.reject(&targeted)

      report = specs.map do |s, r, kind|
        b = of.call(before, s, r)
        a = of.call(after, s, r)
        original = ->(x) { b.find { |y| y['Identifier'] == x['Identifier'] } }
        case kind
        when 'delete' then raise Error, "#{s} rows remain" unless a.empty?
        when 'lower'
          raise Error, "#{s} rows changed" unless a.map { |x| x['Identifier'] } == b.map { |x| x['Identifier'] } && !a.empty?
          raise Error, "#{s} changed beyond Seed" unless a.all? { |x| original.call(x).merge('Seed' => x['Seed']) == x && x['Seed'] <= original.call(x)['Seed'] }
        when 'phrase'
          raise Error, "#{s} rows missing or not one word" unless !a.empty? && a.all? { |x| x['WordLengths'] == ONE_WORD }
          raise Error, "#{s} changed beyond WordLengths" unless a.all? { |x| original.call(x)&.merge('WordLengths' => ONE_WORD) == x }
        end
        { target: s, reading: r, mode: kind, rows_before: b.size, rows_after: a.size, seeds_before: b.map { |x| x['Seed'] },
          seeds_after: a.map { |x| x['Seed'] }, word_lengths_after: a.map { |x| x['WordLengths'] } }
      end
      assist_before, assist_after = [before_db, after_db].map { |db| query(db, 'SELECT * FROM Assist ORDER BY Identifier;') }
      raise Error, 'Assist row mismatch' unless assist_before.size == assist_after.size

      expected = assist_before
      if readback
        expected = assist_before.zip(assist_after).map do |old, live|
          raise Error, 'time moved backwards' if live['LastUpdateTime'] < old['LastUpdateTime']

          old.merge('LastUpdateTime' => live['LastUpdateTime'])
        end
      end
      raise Error, 'unexpected Assist change' unless expected == assist_after

      schema = 'SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name;'
      old, current = [before_db, after_db].map { |db| query(db, schema) }
      added = guards.split(',').flat_map { |g| %W[#{g}_insert #{g}_update] }
      raise Error, 'target guards already exist' if old.any? { |r| added.include?(r['name']) }
      raise Error, 'missing guard' unless added.all? { |n| current.any? { |r| r['name'] == n } }
      raise Error, 'unrelated schema change' unless old == current.reject { |r| added.include?(r['name']) }

      { targets: report, rows_after: after.size,
        assist_timestamp_advanced: assist_before.zip(assist_after).any? { |x, y| x['LastUpdateTime'] != y['LastUpdateTime'] },
        other_assist_fields_unchanged: true, old_guards_preserved: true, triggers_after: current.count { |r| r['type'] == 'trigger' } }
    end

    # Discovery corpus: every learned word with an alphabetic ASCII reading (the user's own vocabulary,
    # highest Seed first, deduplicated) as a one-step prefix before INPUT.
    def discovery(db, input, expected, demote)
      rows = query(db, 'SELECT hex(Reading) AS r, hex(Surface) AS s FROM Words ORDER BY Seed DESC;')
      rows.map { |row| [text(row['r']), text(row['s'])] }.select { |r, _| r.match?(/\A[A-Za-z]+\z/) }.uniq.map do |r, s|
        { prefixSteps: [{ input: r, word: s }], context: s, input: input, expected: expected, demote: demote, mode: 'first' }
      end
    end
  end
end
