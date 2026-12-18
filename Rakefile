# frozen_string_literal: true

require "bundler/setup"
require "minitest/test_task"

Minitest::TestTask.create do |task|
  task.framework = 'require_relative "test/helper"'
end

task default: :test
