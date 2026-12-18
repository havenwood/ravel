# frozen_string_literal: true

require "strscan"

module App::UploadFields
  # Validate extension parameters before ignoring them (RFC 9651).
  PARAMETER_VALUE = %r{
    \?[01] | @?-?\d{1,15} | [A-Za-z*][A-Za-z0-9!\x23$%&'*+.^_\x60|~:/-]*
    | "(?:[\x20-\x21\x23-\x5b\x5d-\x7e]|\\["\\])*"
    | :[A-Za-z0-9+/]*={0,2}: | %"(?:[\x20-\x21\x23-\x24\x26-\x7e]|%[0-9a-f]{2})*"
  }x
  private_constant :PARAMETER_VALUE

  class << self
    def integer(value)
      number = parse(value, /-?\d{1,15}/)&.to_i
      number if number && number >= 0
    end

    def boolean(value)
      item = parse(value, /\?[01]/)
      item == "?1" if item
    end

    private

    def parse(value, pattern)
      scanner = StringScanner.new(value.to_s.b)
      scanner.skip(/ +/)
      item = scanner.scan(pattern)
      return unless item
      while scanner.scan(/; *[a-z*][a-z0-9_.*-]*/)
        return unless valid_parameter?(scanner)
      end
      scanner.skip(/ +/)
      item if scanner.eos?
    end

    def valid_parameter?(scanner)
      return true unless scanner.scan("=")
      value = scanner.scan(/-?\d{1,12}\.\d{1,3}/) || scanner.scan(PARAMETER_VALUE)
      return false unless value
      case value[0]
      when ":"
        data = value[1...-1]
        data.delete("=").size % 4 != 1 && (!data.include?("=") || data.size % 4 == 0)
      when "%"
        value.gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }.force_encoding("UTF-8").valid_encoding?
      else
        true
      end
    end
  end
end
