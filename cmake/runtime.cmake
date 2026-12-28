# Keeps the runtime tree beside the binary in step with the source. Unchanged files are not touched
# (a running daemon reads them) and what left the source is removed, so it is not discovered later.
# Usage: cmake -DSOURCE=<repository> -DDEST=<build>/runtime -P runtime.cmake
#        cmake -DTREE=<build>/runtime -DDEST=<prefix>/share/teia/runtime -P runtime.cmake (install: a tree already put together)
cmake_minimum_required(VERSION 3.20)

if(SOURCE)
  set(TREE "${SOURCE}/runtime")
endif()
if(NOT EXISTS "${TREE}/teia/boot.lua") # nothing to copy would empty DEST
  message(FATAL_ERROR "no runtime tree in ${TREE}: build teia first")
endif()
file(GLOB_RECURSE files RELATIVE "${TREE}" "${TREE}/teia/*")
set(wanted "")
foreach(f IN LISTS files)
  list(APPEND wanted "${f}")
  set("from_${f}" "${TREE}/${f}")
endforeach()
if(SOURCE)
  # Kept elsewhere in the source tree; util.runtime_file knows both places.
  list(APPEND wanted "teia/ui/vendor/preact.js" "teia/extensions.md")
  set("from_teia/ui/vendor/preact.js" "${SOURCE}/third_party/htm/standalone.module.js")
  set("from_teia/extensions.md" "${SOURCE}/docs/EXTENSIONS.md")
endif()

set(dirs "")
foreach(f IN LISTS wanted)
  get_filename_component(d "${f}" DIRECTORY)
  while(d)
    list(APPEND dirs "${d}")
    get_filename_component(d "${d}" DIRECTORY)
  endwhile()
endforeach()
list(REMOVE_DUPLICATES dirs)

# Stale entries go first: a name may have turned from a file into a directory, or back.
file(GLOB_RECURSE present LIST_DIRECTORIES true RELATIVE "${DEST}" "${DEST}/*")
foreach(p IN LISTS present)
  if(IS_DIRECTORY "${DEST}/${p}" AND NOT IS_SYMLINK "${DEST}/${p}")
    set(keep dirs)
  else()
    set(keep wanted)
  endif()
  if(NOT p IN_LIST ${keep})
    file(REMOVE_RECURSE "${DEST}/${p}")
  endif()
endforeach()

# Modes are set, not inherited: the binary refuses a tree its group can write, which a umask of 002 gives.
set(mode OWNER_READ OWNER_WRITE GROUP_READ WORLD_READ)
set(dir_mode ${mode} OWNER_EXECUTE GROUP_EXECUTE WORLD_EXECUTE)
list(SORT dirs) # parents first
foreach(d IN ITEMS "" ${dirs})
  file(MAKE_DIRECTORY "${DEST}/${d}")
  file(CHMOD "${DEST}/${d}" PERMISSIONS ${dir_mode})
endforeach()
foreach(f IN LISTS wanted)
  configure_file("${from_${f}}" "${DEST}/${f}" COPYONLY FILE_PERMISSIONS ${mode})
endforeach()
