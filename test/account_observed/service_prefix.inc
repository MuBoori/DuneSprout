module Framework_db = struct
  include Framework_db
  module Postgres = struct
    include Postgres
    module Unit_of_work = struct
      include Unit_of_work
      let run = Account_commit_observation.run
    end
  end
end
