function t:ret
data modify storage t:log l append value "nest"
execute store result storage t:log n int 1 run function t:ret
function t:fail
return run data get storage t:log n
