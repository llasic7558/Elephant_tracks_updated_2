package classReWriter;

import org.objectweb.asm.*;
import org.objectweb.asm.commons.*;
import java.util.HashMap;
import java.util.Map;
import static org.objectweb.asm.Opcodes.ASM9;

public class ETInlinerAdapter extends ClassVisitor {
	
  public final Map<String,Integer> methodMaxLocals = new HashMap<String,Integer>();

  public ETInlinerAdapter (ClassVisitor cv) {
    super(ASM9, cv);
  }
	
  @Override
  public void visit (int version, int access, String name, String signature,
                     String superName, String[] interfaces ){
    cv.visit(ClassReWriter.outputVersion, access, name, signature, superName, interfaces);
  }

  @Override 
  public MethodVisitor visitMethod (int access, String name, String desc,
                                    String signature, String[] exceptions) {
    MethodVisitor writer = super.visitMethod(access, name, desc, signature, exceptions);
    final String key = name + desc;
    // JSRInlinerAdapter is no longer needed for Java 6+ (JSR/RET instructions are obsolete)
    // We wrap the MethodVisitor to track maxLocals
    return new MethodVisitor(ASM9, writer) {
        @Override
        public void visitMaxs (int maxStack, int maxLocals) {
          methodMaxLocals.put(key, maxLocals);
          super.visitMaxs(maxStack, maxLocals);
        }
      };
  }

}

// Local Variables:
// mode:Java
// c-basic-offset:2
// indent-tabs-mode:nil
// End:
