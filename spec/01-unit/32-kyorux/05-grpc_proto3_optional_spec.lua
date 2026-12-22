-- Kyorux: exercise proto3 optional field presence through the shared gRPC loader.

local grpc = require "kong.tools.grpc"
local pb = require "pb"
local protoc = require "protoc"


describe("gRPC proto3 optional fields", function()
  local previous_state

  lazy_setup(function()
    previous_state = pb.state(nil)
    protoc.reload()
  end)

  lazy_teardown(function()
    pb.state(previous_state)
  end)

  it("loads the schema and preserves field presence through a round trip", function()
    local loader = grpc.new()
    assert.truthy(loader:each_method("spec/fixtures/grpc/proto3_optional.proto"))

    local message_type = "proto3_optional.OptionalMessage"
    local omitted = pb.decode(message_type, pb.encode(message_type, {}))
    assert.is_nil(omitted.enabled)

    local explicit_false = pb.decode(message_type, pb.encode(message_type, { enabled = false }))
    assert.is_false(explicit_false.enabled)
  end)
end)
