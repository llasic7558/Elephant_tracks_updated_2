public class TestProgram {
    public static void main(String[] args) {
        System.out.println("Starting Elephant Tracks test...");
        
        // Create some objects to track
        String[] array = new String[10];
        for (int i = 0; i < 10; i++) {
            array[i] = "Object " + i;
        }
        
        // Create some temporary objects (for GC)
        for (int i = 0; i < 100; i++) {
            String temp = "Temporary " + i;
        }
        
        System.out.println("Test complete. Created objects and performed allocations.");
    }
}
