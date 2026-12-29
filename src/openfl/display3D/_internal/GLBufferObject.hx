package openfl.display3D._internal;

#if (cpp && (windows || mac || linux) && !android && !ios && !tvos && !winrt && !rpi && lime_opengl && lime_cffi && !cppia && haxe_ver >= 4.3)
import lime._internal.backend.native.NativeOpenGLRenderContext;
import lime.graphics.opengl.GLBuffer;
import lime.utils.DataPointer;

/** A buffer object operated on by whichever shared OpenGL context is current. **/
@:noCompletion class GLBufferObject
{
	public var id(default, null):GLBuffer;

	private var __gl:NativeOpenGLRenderContext;
	private var __target:Int;

	public function new(gl:NativeOpenGLRenderContext, target:Int)
	{
		__gl = gl;
		__target = target;
		id = gl.createBuffer();
		if (id == null) throw "Could not create OpenGL buffer";
	}

	public function bind():Void
	{
		__gl.bindBuffer(__target, id);
	}

	public function unbind():Void
	{
		__gl.bindBuffer(__target, null);
	}

	public function allocate(bytes:Int, usage:Int):Void
	{
		bind();
		__gl.bufferData(__target, bytes, 0, usage);
	}

	public function map(offset:Int, length:Int, access:Int, onMapped:DataPointer->Void):Bool
	{
		bind();

		var pointer = __gl.mapBufferRange(__target, offset, length, access);
		if (pointer == 0) return false;

		try
		{
			onMapped(pointer);
		}
		catch (error:Dynamic)
		{
			unmap();
			throw error;
		}

		return unmap();
	}

	public function unmap():Bool
	{
		bind();
		return __gl.unmapBuffer(__target);
	}

	public function dispose():Void
	{
		if (id == null) return;
		__gl.deleteBuffer(id);
		id = null;
	}
}
#end
