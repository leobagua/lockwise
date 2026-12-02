# frozen_string_literal: true

require 'pg'
require 'lockwise'
require_relative 'support/database'
require_relative 'support/intruder'
require_relative 'support/roles'
require_relative 'support/tables'
require_relative 'support/traffic'
require_relative 'support/vacuums'

RSpec.configure do |config|
  config.include Database
  config.include Intruder
  config.include Roles
  config.include Tables
  config.include Vacuums
  config.disable_monkey_patching!
end
