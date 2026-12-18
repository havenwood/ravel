# frozen_string_literal: true

require_relative "helper"

class UploadFieldsTest < Minitest::Test
  def test_integer
    assert_equal 0, App::UploadFields.integer("-0")
    assert_equal 3, App::UploadFields.integer(' 03;note="a,b;c" ')
    assert_equal 999_999_999_999_999, App::UploadFields.integer("999999999999999")
    [nil, "?1", "-1", "1.0", "1, 2", "0" * 16].each do |value|
      assert_nil App::UploadFields.integer(value), value.inspect
    end
  end

  def test_boolean
    assert_equal false, App::UploadFields.boolean("?0;flag")
    assert_equal true, App::UploadFields.boolean('?1;binary=:YQ==:;text=%"%c3%a9"')
    [nil, "0", "?2", "?0;bad=", "?1;binary=:a:", '?1;text=%"%ff"'].each do |value|
      assert_nil App::UploadFields.boolean(value), value.inspect
    end
  end
end
