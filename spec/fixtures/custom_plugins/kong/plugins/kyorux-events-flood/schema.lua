-- Test plugin for #58: floods worker events (cache invalidations) so the
-- bounded events queue overflows.
return {
  name = "kyorux-events-flood",
  fields = {
    { config = {
        type = "record",
        fields = {
          { count = { type = "integer", default = 500 } },
        },
    }, },
  },
}
