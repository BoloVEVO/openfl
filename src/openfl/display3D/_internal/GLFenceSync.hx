package openfl.display3D._internal;

#if (cpp && (windows || mac || linux) && !android && !ios && !tvos && !winrt && !rpi && lime_opengl && lime_cffi && !cppia && haxe_ver >= 4.3)
import haxe.Int64;
import lime._internal.backend.native.NativeOpenGLRenderContext;
import lime.graphics.opengl.GLSync;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadBackendError;
import sys.thread.Mutex;

/** A shared-context fence whose callback is dispatched on the render thread. **/
@:noCompletion class GLFenceSync
{
	private var __gl:NativeOpenGLRenderContext;
	private var __mutex:Mutex = new Mutex();
	private var __callbacks:Array<GLFenceCallback> = [];

	public function new(gl:NativeOpenGLRenderContext)
	{
		__gl = gl;
	}

	/** Called with the producing OpenGL context current. **/
	public function insertFence(callback:Void->Bool):Void
	{
		__mutex.acquire();
		var error:Dynamic = null;
		try
		{
			var sync = __gl.fenceSync(__gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
			if (sync == null) throw "Could not create an OpenGL upload fence";
			__callbacks.push({sync: sync, callback: callback});
			__gl.flush();
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}
		__mutex.release();
		if (error != null) throw error;
	}

	/** Poll without blocking; called with the rendering context current. **/
	public function checkSignaled():Bool
	{
		__mutex.acquire();
		var ready = false;
		var error:Dynamic = null;
		try
		{
			if (__callbacks.length > 0) ready = __checkSignaled(__callbacks[0].sync);
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}
		__mutex.release();
		if (error != null) throw error;
		return ready;
	}

	private function __checkSignaled(sync:GLSync):Bool
	{
		var state = __gl.clientWaitSync(sync, 0, Int64.ofInt(0));
		if (state == __gl.ALREADY_SIGNALED || state == __gl.CONDITION_SATISFIED) return true;
		if (state == __gl.TIMEOUT_EXPIRED) return false;
		throw new TextureUploadBackendError('Could not poll the OpenGL upload fence: ${state}', true);
	}

	public function runCallbacks():Void
	{
		runfencecallback();
	}

	private function runfencecallback():Void
	{
		__mutex.acquire();
		var ready:Array<Void->Bool> = [];
		var error:Dynamic = null;
		try
		{
			var i = 0;
			while (i < __callbacks.length)
			{
				var entry = __callbacks[i];
				if (!__checkSignaled(entry.sync))
				{
					i++;
					continue;
				}
				__gl.deleteSync(entry.sync);
				__callbacks.splice(i, 1);
				if (entry.callback != null) ready.push(entry.callback);
			}
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}
		__mutex.release();

		for (callback in ready)
		{
			try
				callback()
			catch (exception:Dynamic)
			{
				if (error == null) error = exception;
			}
		}
		if (error != null) throw error;
	}

	/** Discard the callback, deleting the sync only while a context is available. **/
	public function dispose(contextAvailable:Bool):Void
	{
		__mutex.acquire();
		var callbacks = __callbacks;
		__callbacks = [];
		__mutex.release();
		if (contextAvailable) for (entry in callbacks)
			__gl.deleteSync(entry.sync);
	}
}

private typedef GLFenceCallback =
{
	var sync:GLSync;
	var callback:Void->Bool;
}
#end
