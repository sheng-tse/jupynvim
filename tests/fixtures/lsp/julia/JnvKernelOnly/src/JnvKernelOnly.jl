module JnvKernelOnly

export jnv_marker

"""
    jnv_marker()

JNV_MARKER_DOC: this function is defined only in the notebook kernel's own
project, so a language server that does not run in that project cannot know it.
"""
jnv_marker() = 42

end
