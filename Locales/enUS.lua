local _, ns = ...

-- The English text is the key, so it is also the fallback for every missing translation.
ns.L = setmetatable({}, { __index = function(_, text) return text end })
